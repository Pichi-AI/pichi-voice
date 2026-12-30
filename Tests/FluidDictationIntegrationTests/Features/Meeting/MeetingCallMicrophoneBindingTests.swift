import ApplicationServices
import CryptoKit
import Foundation
import PichiCallObservation
import XCTest
@testable import FluidVoice_Debug

/// One Kontur Talk page in Chrome, observed on a synthetic clock through the production gate.
@MainActor
private final class ReopenedCallFixture {
    let clock = TileBindingClock()
    let page = BrowserMuteFixture(konturRoom: "team/sample-room")
    let host: @Sendable () -> UInt64
    let source: MeetingBrowserSignals
    let probe: BindingProbe
    let observer: MeetingModuleMicrophoneObserver
    private let id = UUID()
    private let application: MeetingApplicationIdentity?
    private let gate: MeetingMicrophonePrivacyGate
    private let control: MeetingMicrophoneRecordingControl
    private let states = BindingStates([])
    private unowned let test: XCTestCase

    /// The recorder and the observer both publish the first state.
    var changes: [MeetingMicrophoneMuteState] {
        self.states.states.reduce(into: []) { if $0.last != $1 { $0.append($1) } }
    }
    var indications: [String] { self.states.indications }

    init(_ test: XCTestCase, selectsBrowser: Bool = true) {
        let clock = self.clock
        let origin = mach_absolute_time()
        let host: @Sendable () -> UInt64 = {
            origin + MeetingMicrophoneMuteMonitor.hostTime(nanoseconds: UInt64(clock.now * 1_000_000_000))
        }
        self.test = test
        self.host = host
        self.source = MeetingBrowserSignals(transport: nil, hostTime: host, now: { clock.now })
        self.probe = BindingProbe(
            bundle: BrowserMuteFixture.chrome,
            url: "https://team.ktalk.ru/sample-room",
            leave: "Leave meeting",
            hostTime: host
        )
        self.application = selectsBrowser
            ? .init(bundleIdentifier: BrowserMuteFixture.chrome, processID: 42, displayName: "Chrome") : nil
        self.gate = MeetingMicrophonePrivacyGate(
            configuration: .init(admissionPolicy: .latchedTransitions),
            hostTime: host,
            automaticWatchdog: false
        )
        self.control = MeetingMicrophoneRecordingControl(gate: self.gate, hostTime: host, publish: self.states.appendState)
        self.observer = MeetingModuleMicrophoneObserver(
            application: self.application,
            snapshot: MeetingCommunicationModuleHost.snapshot,
            probe: self.probe,
            runningOwners: { [.init(processID: 42, bundleIdentifier: BrowserMuteFixture.chrome, bundlePath: "")] },
            hostTime: host,
            onStatus: self.states.report,
            handler: self.control.observe
        )
    }

    func start(_ mute: String?) {
        self.source.start {}
        if let mute { self.source.receive(42, data: self.page.event(1, mute)) }
        let initial = self.source.observeMicrophone(id: self.id, application: self.application) { [observer] in observer.receiveBrowser($0) }
        self.observer.start(browser: initial)
    }

    func setManualMute(_ value: Bool) { self.control.setManuallyMuted(value) }

    /// Without a label the call window is not readable, as when its tab is in the background.
    func poll(_ label: String? = nil, frame: Int = 1, muteOnly: Bool = false, document: String? = nil) async {
        let read = self.test.expectation(description: "Call window read")
        self.probe.configure(label.map { [42: ($0, frame)] } ?? [:], muteOnly: muteOnly, document: document)
        self.probe.onRead = { _ in read.fulfill() }
        self.observer.requestPoll()
        await self.test.fulfillment(of: [read], timeout: 2)
        self.probe.onRead = nil
    }

    func finish() async {
        await self.observer.stop()
        self.source.removeMicrophone(id: self.id)
        self.source.stop()
        self.control.finish()
        await self.gate.stop()
    }
}

final nonisolated class BindingProbe: MeetingCommunicationObservationReading, @unchecked Sendable {
    let bundle: String
    let url: String
    let leave: String
    private let lock = NSLock()
    private var states: [Int32: (String, Int)] = [:]
    private var requests: [Int32] = []
    private var muteOnly = false
    private var document: String?
    private let hostTime: @Sendable () -> UInt64
    var requiresFocusedWindow = false
    var simulateOwnedFocus = false
    var unavailablePID: Int32?
    private var readCallback: (@Sendable (Int32) -> Void)?
    private var requestCallback: (@Sendable () -> Void)?
    /// Runs before the answer to a reading is queued, for an event that overtakes it.
    var beforeAnswer: (@Sendable () -> Void)? {
        get { self.lock.withLock { self.requestCallback } }
        set { self.lock.withLock { self.requestCallback = newValue } }
    }
    var onRead: (@Sendable (Int32) -> Void)? {
        get { self.lock.withLock { self.readCallback } }
        set { self.lock.withLock { self.readCallback = newValue } }
    }

    init(bundle: String = "com.apple.Safari", url: String = "https://telemost.yandex.ru/j/fixture", leave: String = "Выйти из встречи",
         hostTime: @escaping @Sendable () -> UInt64 = { mach_absolute_time() }) {
        self.bundle = bundle
        self.url = url
        self.leave = leave
        self.hostTime = hostTime
    }

    func configure(_ values: [Int32: (String, Int)], muteOnly: Bool = false, document: String? = nil) {
        self.lock.withLock {
            self.states = values
            self.muteOnly = muteOnly
            self.document = document
        }
    }
    var visited: [Int32] { self.lock.withLock { self.requests } }
    func request(application: MeetingApplicationIdentity, boundWindowID: UInt32?, boundDocument: String?, allowFocusedBrowserWindow: Bool, modules: MeetingCommunicationModuleSnapshot,
                 completion: @escaping @Sendable ([MeetingCommunicationObservation]?) -> Void) {
        let pid = application.processID ?? 0
        let (value, url) = self.lock.withLock {
            self.requests.append(pid)
            return (self.states[pid], self.document ?? self.url)
        }
        self.beforeAnswer?()
        if self.requiresFocusedWindow && !allowFocusedBrowserWindow { completion([]) }
        else if pid == self.unavailablePID { completion(nil) }
        else if let (label, frameID) = value {
            let snapshot = CommunicationObservationSnapshot(
                bundleIdentifier: self.bundle,
                processID: pid,
                windowID: 7,
                documentURL: url,
                controls: [.init(role: "AXButton", labels: [self.leave]), .init(role: "AXButton", labels: [label])]
            )
            if let evidence = modules.resolve(snapshot) {
                // Stand-in AX identities distinguish two documents with exactly the same URL.
                let frame = AXUIElementCreateApplication(pid_t(frameID))
                let version = MeetingAXDocumentVersion(urlFingerprint: url.hashValue, frames: [frame])
                completion([.init(
                    snapshot: snapshot,
                    evidence: evidence,
                    acquiredAtHostTime: self.hostTime(),
                    documentVersion: version,
                    muteOnly: self.lock.withLock { self.muteOnly }
                )])
            } else { completion([]) }
        } else { completion([]) }
        self.onRead?(pid)
    }
    func ownsFocus(application: MeetingApplicationIdentity, windowID: UInt32, boundDocument: String?, documentVersion: MeetingAXDocumentVersion?) -> Bool {
        self.simulateOwnedFocus && application.processID == 42 && windowID == 7 && boundDocument == self.url
    }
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
    private var status: [String] = []
    func report(_ value: MeetingCallObservationStatus) { self.lock.withLock { self.status.append("\(value)") } }
    var indications: [String] { self.lock.withLock { self.status } }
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

nonisolated struct BrowserMuteFixture {
    let provider: String
    let session = UUID()
    let room: String
    static let chrome = "com.google.Chrome"

    init(_ provider: String = "google-meet") {
        self.provider = provider
        self.room = provider == "google-meet" ? "abc-defg-hij" : "12345678901234"
    }

    init(konturRoom: String) {
        self.provider = "kontur-talk"
        self.room = konturRoom
    }

    func event(_ sequence: Int, _ mute: String, pinned: Bool = false, phase: String = "connected", delay: Int = 0) -> Data {
        let message = [self.session.uuidString.lowercased(), self.provider, self.room].joined(separator: "\n")
        let tag = SHA256.hash(data: Data(message.utf8)).map { String(format: "%02x", $0) }.joined()
        let time = Int(Date().timeIntervalSince1970 * 1_000) - delay
        return Data("""
        {"version":2,"provider":"\(self.provider)","session":"\(self.session.uuidString.lowercased())","sequence":\(sequence),
        "phase":"\(phase)","mute":"\(mute)","sharing":"unknown","participants":null,"activeSpeakers":null,
        "sampledAtMs":\(time),"pinned":\(pinned),"roomTag":"\(tag)"}
        """.utf8)
    }

    func roster(_ sequence: Int, mute: String = "muted", pinned: Bool, count: Int, active: Int, sharing: String) throws -> Data {
        let packet = self.event(sequence, mute, pinned: pinned)
        var row = try XCTUnwrap(JSONSerialization.jsonObject(with: packet) as? [String: Any])
        row["participants"] = count
        row["activeSpeakers"] = active
        row["sharing"] = sharing
        return try JSONSerialization.data(withJSONObject: row)
    }

    final class Keys: MeetingCallKeyListening {
        func start() -> Bool { true }
        func stop() {}
    }
}

final class MeetingCallMicrophoneBindingTests: XCTestCase {
    @MainActor
    func testBoundWindowNeedsAnActualMicrophoneReadingAndAnotherFrameCannotRenewIt() async {
        let call = ReopenedCallFixture(self)
        call.start(nil)
        await call.poll("Other control")
        await call.poll()
        XCTAssertTrue(call.indications.isEmpty, "Kontur requires a complete toolbar even for binding")
        call.clock.set(1)
        await call.poll("Turn off microphone")
        await call.poll()
        call.clock.set(8)
        await call.poll()
        XCTAssertEqual(call.indications, ["bound", "synchronizationChanged(true)"])
        call.clock.set(9)
        await call.poll("Turn off microphone", frame: 2)
        await call.poll()
        call.clock.set(12)
        call.probe.unavailablePID = 42
        await call.poll()
        XCTAssertEqual(call.indications.last, "synchronizationChanged(false)")
        call.probe.unavailablePID = nil
        await call.poll("Turn off microphone")
        await call.finish()
        XCTAssertEqual(call.indications, ["bound", "synchronizationChanged(true)",
                                          "synchronizationChanged(false)", "synchronizationChanged(true)"])
        XCTAssertEqual(call.changes, [.unmuted])
    }

    @MainActor
    func testPinnedPageHeartbeatRenewsConfirmationWithoutPublishingAnotherMicrophoneChange() async {
        let call = ReopenedCallFixture(self)
        call.start(nil)
        for (sequence, time) in [1.0, 7.0].enumerated() {
            call.clock.set(time)
            call.source.receive(42, data: call.page.event(sequence + 1, "unmuted", pinned: true))
            await call.poll()
        }
        call.clock.set(13)
        await call.poll()
        XCTAssertEqual(call.indications, ["bound", "synchronizationChanged(true)"])
        call.clock.set(18)
        await call.poll()
        XCTAssertEqual(call.indications.last, "synchronizationChanged(false)")
        call.clock.set(19)
        call.source.receive(42, data: call.page.event(3, "unmuted", pinned: true))
        await call.poll()
        await call.finish()
        XCTAssertEqual(call.indications.last, "synchronizationChanged(true)")
        XCTAssertEqual(call.changes, [.unmuted])
    }

    @MainActor
    func testQueuedUnmuteUsesTheSelectedProcessScopeAndGlobalOverflowFence() throws {
        let now = mach_absolute_time()
        let source = MeetingBrowserSignals(transport: nil, hostTime: { now }, now: { 0 })
        let page = BrowserMuteFixture()
        var chrome = MeetingApplicationIdentity(bundleIdentifier: BrowserMuteFixture.chrome, processID: 42, displayName: "Chrome")
        let exactID = UUID(), allID = UUID()
        source.start {}
        defer {
            source.removeMicrophone(id: exactID)
            source.removeMicrophone(id: allID)
            source.stop()
        }
        source.receive(42, data: page.event(1, "unmuted"))
        let exact = try XCTUnwrap(source.observeMicrophone(id: exactID, application: chrome) { _ in })
        chrome.capturesAllInstances = true
        let all = try XCTUnwrap(source.observeMicrophone(id: allID, application: chrome) { _ in })
        XCTAssertTrue(exact.canUnmute(at: now))
        XCTAssertTrue(all.canUnmute(at: now))

        let other = BrowserMuteFixture("yandex-telemost")
        source.receive(99, data: other.event(1, "muted"))
        source.receive(99, data: other.event(2, "unknown", phase: "ended"))
        XCTAssertFalse(all.canUnmute(at: now))
        XCTAssertTrue(exact.canUnmute(at: now))
        source.forget(99)
        XCTAssertTrue(exact.canUnmute(at: now))
        for _ in 0..<24 { source.receive(99, data: BrowserMuteFixture().event(1, "muted")) }
        XCTAssertFalse(exact.canUnmute(at: now))
    }

    func testAReusedKonturButtonCanVetoOnlyAnAlreadyBoundWindow() async {
        let probe = BindingProbe(bundle: BrowserMuteFixture.chrome, url: "https://team.ktalk.ru/sample-room", leave: "Leave meeting")
        let states = BindingStates([])
        let observer = MeetingModuleMicrophoneObserver(
            application: .init(bundleIdentifier: probe.bundle, processID: 42, displayName: "Chrome"),
            snapshot: MeetingCommunicationModuleHost.snapshot,
            probe: probe,
            handler: { states.append($0) }
        )
        observer.start()
        func poll(_ label: String, only: Bool, frame: Int = 1) async {
            probe.configure([42: (label, frame)], muteOnly: only)
            for _ in 0..<2 {
                let read = expectation(description: "Observe the local toolbar")
                probe.onRead = { _ in read.fulfill() }
                observer.requestPoll()
                await fulfillment(of: [read], timeout: 2)
                probe.onRead = nil
            }
        }
        await poll("Turn on microphone", only: true, frame: 2)
        XCTAssertEqual(states.states, [.unmuted])
        await poll("Turn off microphone", only: false)
        await poll("Turn on microphone", only: true)
        XCTAssertEqual(states.states, [.unmuted, .muted])
        await poll("Turn off microphone", only: true)
        XCTAssertEqual(states.states, [.unmuted, .muted])
        await poll("Turn off microphone", only: false)
        await observer.stop()
        XCTAssertEqual(states.states, [.unmuted, .muted, .unmuted])
    }

    @MainActor
    func testExpiredUnconfirmedOpenDoesNotHideANewNativeMute() async throws {
        let clock = TileBindingClock()
        let origin = mach_absolute_time()
        let host: @Sendable () -> UInt64 = {
            origin + MeetingMicrophoneMuteMonitor.hostTime(nanoseconds: UInt64(clock.now * 1_000_000_000))
        }
        let source = MeetingBrowserSignals(transport: nil, hostTime: host, now: { clock.now })
        let chrome = MeetingApplicationIdentity(bundleIdentifier: BrowserMuteFixture.chrome, processID: 42, displayName: "Chrome")
        let page = BrowserMuteFixture(konturRoom: "team/previous")
        let probe = BindingProbe(
            bundle: BrowserMuteFixture.chrome,
            url: "https://team.ktalk.ru/next",
            leave: "Leave meeting",
            hostTime: host
        )
        let states = BindingStates([])
        let observer = MeetingModuleMicrophoneObserver(
            application: chrome,
            snapshot: MeetingCommunicationModuleHost.snapshot,
            probe: probe,
            hostTime: host,
            handler: { states.append($0) }
        )
        let id = UUID()
        source.start {}
        source.receive(42, data: page.event(1, "unmuted"))
        let initial = try XCTUnwrap(source.observeMicrophone(id: id, application: chrome) { observer.receiveBrowser($0) })
        observer.start(browser: initial)
        XCTAssertEqual(states.states, [.unmuted])
        clock.set(11)
        let read = expectation(description: "The new window is now the only source")
        probe.configure([42: ("Turn on microphone", 2)])
        probe.onRead = { _ in read.fulfill() }
        observer.requestPoll()
        await fulfillment(of: [read], timeout: 2)
        await observer.stop()
        source.removeMicrophone(id: id)
        source.stop()
        XCTAssertEqual(states.states, [.unmuted, .muted])
    }

    @MainActor
    func testDeferredKonturUnmuteRequiresUninterruptedUniquenessUntilWindowConfirmation() async {
        for scenario in ["live", "brief", "legacy", "expired", "newMute", "sameRoomMute"] {
            let clock = TileBindingClock()
            let origin = mach_absolute_time()
            let host: @Sendable () -> UInt64 = {
                origin + MeetingMicrophoneMuteMonitor.hostTime(nanoseconds: UInt64(clock.now * 1_000_000_000))
            }
            let source = MeetingBrowserSignals(transport: nil, hostTime: host, now: { clock.now })
            let page = BrowserMuteFixture(konturRoom: "team/sample-room")
            let other = scenario == "sameRoomMute" ? BrowserMuteFixture(konturRoom: page.room) : BrowserMuteFixture()
            let probe = BindingProbe(
                bundle: BrowserMuteFixture.chrome,
                url: "https://team.ktalk.ru/sample-room",
                leave: "Leave meeting",
                hostTime: host
            )
            let chrome = MeetingApplicationIdentity(bundleIdentifier: probe.bundle, processID: 42, displayName: "Chrome")
            let states = BindingStates([])
            let gate = MeetingMicrophonePrivacyGate(
                configuration: .init(admissionPolicy: .latchedTransitions),
                hostTime: host,
                automaticWatchdog: false
            )
            let control = MeetingMicrophoneRecordingControl(gate: gate, hostTime: host, publish: states.appendState)
            let observer = MeetingModuleMicrophoneObserver(
                application: chrome,
                snapshot: MeetingCommunicationModuleHost.snapshot,
                probe: probe,
                hostTime: host,
                handler: control.observe
            )
            func poll(confirm: Bool = false, muted: Bool = false, frame: Int = 1) async {
                let read = expectation(description: "Read \(scenario)")
                probe.configure(confirm ? [42: (muted ? "Turn on microphone" : "Turn off microphone", frame)] : [:])
                probe.onRead = { _ in read.fulfill() }
                observer.requestPoll()
                await fulfillment(of: [read], timeout: 2)
                probe.onRead = nil
            }
            let id = UUID()
            source.start {}
            source.receive(42, data: page.event(1, "muted"))
            let initial = source.observeMicrophone(id: id, application: chrome) { observer.receiveBrowser($0) }
            observer.start(browser: initial)
            let closed: [MeetingMicrophoneMuteState] = [.unmuted, .muted]
            XCTAssertEqual(states.states, closed, scenario)
            clock.set(0.1)
            if scenario != "sameRoomMute" { source.receive(42, data: page.event(2, "unmuted")) }
            await poll() // The observer has queued A, but has not seen any window yet.
            clock.set(0.2)
            switch scenario {
            case "sameRoomMute": source.receive(42, data: other.event(1, "muted"))
            case "live", "brief":
                source.receive(42, data: other.event(1, "unmuted"))
                if scenario == "brief" { source.receive(42, data: other.event(2, "unknown", phase: "ended")) }
            case "legacy":
                // No v2 callback reaches the observer for either Teams event.
                for (sequence, phase, mute) in [(1, "connected", "unmuted"), (2, "ended", "unknown")] {
                    source.receive(42, data: Data("""
                    {"version":1,"provider":"microsoft-teams","session":"\(other.session.uuidString)","sequence":\(sequence),
                    "phase":"\(phase)","mute":"\(mute)","sharing":"unknown","participants":null,"activeSpeakers":null}
                    """.utf8))
                }
            case "expired": clock.set(0.8)
            case "newMute": source.receive(42, data: page.event(3, "muted"))
            default: XCTFail(scenario)
            }
            await poll(confirm: true, muted: scenario == "sameRoomMute", frame: scenario == "sameRoomMute" ? 2 : 1)
            await poll()
            XCTAssertEqual(states.states, closed, scenario)
            if scenario == "live" || scenario == "sameRoomMute" { source.receive(42, data: other.event(2, "unknown", phase: "ended")) }
            if scenario == "expired" { clock.set(11) }
            await poll(confirm: true)
            await poll()
            XCTAssertEqual(states.states, closed, "Window alone cannot revive \(scenario)")

            clock.set(clock.now + 0.1)
            source.receive(42, data: page.event(4, "unmuted"))
            await poll()
            XCTAssertEqual(states.states, closed, "A discarded grant must not bind the page in \(scenario)")
            await poll(confirm: true)
            await observer.stop()
            source.removeMicrophone(id: id)
            source.stop()
            control.finish()
            await gate.stop()
            XCTAssertEqual(states.states, closed + [.unmuted], "Fresh joint confirmation after \(scenario)")
        }
    }

    @MainActor
    func testPinnedUnmuteQueuedBeforeMuteOrEndCannotOpenEvenWithAnUnchangedRoster() async throws {
        let clock = TileBindingClock()
        let origin = mach_absolute_time()
        let host: @Sendable () -> UInt64 = {
            origin + MeetingMicrophoneMuteMonitor.hostTime(nanoseconds: UInt64(clock.now * 1_000_000_000))
        }
        let source = MeetingBrowserSignals(transport: nil, hostTime: host, now: { clock.now })
        let page = BrowserMuteFixture("yandex-telemost")
        let chrome = MeetingApplicationIdentity(bundleIdentifier: BrowserMuteFixture.chrome, processID: 42, displayName: "Chrome")
        let id = UUID()
        var queued: [MeetingBrowserMuteSample] = []
        source.start {}
        defer {
            source.removeMicrophone(id: id)
            source.stop()
        }
        source.receive(42, data: page.event(1, "muted", pinned: true))
        let initial = try XCTUnwrap(source.observeMicrophone(id: id, application: chrome) { queued.append($0) })
        let unmute = try page.roster(2, mute: "unmuted", pinned: true, count: 2, active: 0, sharing: "inactive")
        let mute = try page.roster(3, pinned: true, count: 2, active: 0, sharing: "inactive")
        let states = BindingStates([])
        let probe = BindingProbe()
        let observer = MeetingModuleMicrophoneObserver(
            application: chrome,
            snapshot: MeetingCommunicationModuleHost.snapshot,
            probe: probe,
            hostTime: host,
            handler: states.append
        )
        observer.start(browser: initial)
        func deliver() {
            for sample in queued { observer.receiveBrowser(sample) }
            queued.removeAll()
        }
        func drain() async {
            let read = expectation(description: "The empty probe follows the queued browser events")
            probe.onRead = { _ in read.fulfill() }
            observer.requestPoll()
            await fulfillment(of: [read], timeout: 2)
            probe.onRead = nil
        }
        // Delay dispatch until the transport has seen a newer event. Both
        // transitions still have an eligible pinned two-person roster.
        clock.set(0.1)
        source.receive(42, data: unmute)
        XCTAssertEqual(queued.first?.canUnmute(at: host()), true)
        source.receive(42, data: mute)
        XCTAssertEqual(queued.first?.canUnmute(at: host()), false)
        deliver()
        await drain()
        XCTAssertEqual(states.states, [.muted])
        clock.set(0.2)
        source.receive(42, data: page.event(4, "unmuted", pinned: true))
        deliver()
        await drain()
        XCTAssertEqual(states.states, [.muted, .unmuted])
        clock.set(0.3)
        let other = BrowserMuteFixture()
        source.receive(42, data: page.event(5, "muted", pinned: true))
        source.receive(42, data: other.event(1, "unmuted"))
        deliver()
        await drain()
        XCTAssertEqual(states.states, [.muted, .unmuted, .muted])
        clock.set(0.4)
        source.receive(42, data: other.event(2, "unknown", phase: "ended"))
        source.receive(42, data: page.event(6, "unmuted", pinned: true))
        source.receive(42, data: page.event(7, "unknown", phase: "ended"))
        deliver()
        await observer.stop()
        XCTAssertEqual(states.states, [.muted, .unmuted, .muted])
    }

    @MainActor
    func testNativeRecoveryRequiresCurrentBrowserSilenceIncludingV1AndOverflow() async throws {
        for scenario in ["otherLive", "otherExpired", "overflow", "otherProcess", "beforeWindow", "vetoOnly"] {
            let clock = TileBindingClock()
            let origin = mach_absolute_time()
            let host: @Sendable () -> UInt64 = {
                origin + MeetingMicrophoneMuteMonitor.hostTime(nanoseconds: UInt64(clock.now * 1_000_000_000))
            }
            let source = MeetingBrowserSignals(transport: nil, hostTime: host, now: { clock.now })
            let page = BrowserMuteFixture()
            let probe = BindingProbe(bundle: BrowserMuteFixture.chrome, url: "https://meet.google.com/abc-defg-hij", leave: "Leave call", hostTime: host)
            let application = MeetingApplicationIdentity(bundleIdentifier: probe.bundle, processID: 42, displayName: "Chrome")
            let states = BindingStates([])
            let observer = MeetingModuleMicrophoneObserver(
                application: application,
                snapshot: MeetingCommunicationModuleHost.snapshot,
                probe: probe,
                hostTime: host,
                handler: { states.append($0) }
            )
            let id = UUID()
            source.start {}
            source.receive(42, data: page.event(1, "muted", pinned: true))
            let initial = source.observeMicrophone(id: id, application: application) { observer.receiveBrowser($0) }
            observer.start(browser: initial)
            func poll(_ label: String, muteOnly: Bool = false) async {
                // The observer enqueues each result before onRead. The second
                // request confirms the preceding result ran on this clock.
                for _ in 0..<2 {
                    let read = expectation(description: "Read \(scenario)")
                    probe.configure([42: (label, 1)], muteOnly: muteOnly)
                    probe.onRead = { _ in read.fulfill() }
                    observer.requestPoll()
                    await fulfillment(of: [read], timeout: 2)
                    probe.onRead = nil
                }
            }
            clock.set(0.1)
            if scenario == "beforeWindow" {
                let other = BrowserMuteFixture()
                source.receive(42, data: other.event(1, "unmuted"))
                source.receive(42, data: other.event(2, "unknown", phase: "ended"))
            }
            await poll("Turn on microphone")
            clock.set(5)
            if scenario == "vetoOnly" { await poll("Turn on microphone", muteOnly: true) }
            for _ in 0..<(scenario == "overflow" ? 24 : 1) where scenario != "beforeWindow" && scenario != "vetoOnly" {
                let v1 = Data("""
                {"version":1,"provider":"microsoft-teams","session":"\(UUID().uuidString)","sequence":1,
                "phase":"connected","mute":"unmuted","sharing":"unknown","participants":null,"activeSpeakers":null}
                """.utf8)
                source.receive(scenario == "overflow" || scenario == "otherProcess" ? 99 : 42, data: v1)
            }
            if scenario == "otherExpired" {
                source.receive(42, data: page.event(2, "muted", pinned: true))
            }
            clock.set(11)
            await poll("Turn off microphone")
            if scenario != "otherProcess" && scenario != "vetoOnly" { XCTAssertEqual(states.states, [.muted], scenario) }
            if scenario == "otherExpired" || scenario == "overflow" {
                clock.set(16)
                XCTAssertEqual(states.states, [.muted], "Expiry alone cannot unmute")
                await poll("Turn off microphone")
            }
            await observer.stop()
            source.removeMicrophone(id: id)
            source.stop()
            let blocked = scenario == "otherLive" || scenario == "beforeWindow"
            XCTAssertEqual(states.states, blocked ? [.muted] : [.muted, .unmuted], scenario)
        }
    }

    @MainActor
    func testUnverifiedInitialMuteCannotBeLiftedByAnotherOrContradictoryTab() async throws {
        for scenario in ["differentURL", "sameURL", "replacement", "end", "confirmed"] {
            let page = BrowserMuteFixture()
            let source = MeetingBrowserSignals(transport: nil)
            let states = BindingStates([])
            let room = scenario == "differentURL" ? "xyz-abcd-xyz" : page.room
            let probe = BindingProbe(bundle: BrowserMuteFixture.chrome, url: "https://meet.google.com/\(room)", leave: "Leave call")
            let service = MeetingCallObservationService(
                automaticScheduling: false,
                browserSignals: source,
                microphoneFactory: { application, _, _, handler in
                    MeetingModuleMicrophoneObserver(application: application, snapshot: MeetingCommunicationModuleHost.snapshot,
                                                    probe: probe, handler: handler)
                },
                keyListenerFactory: { _ in BrowserMuteFixture.Keys() }
            )
            source.start {}
            source.receive(42, data: page.event(1, "muted"))
            let token = service.makeMicrophoneObservation(
                application: .init(bundleIdentifier: probe.bundle, processID: 42, displayName: "Chrome"), handler: { states.append($0) }
            )
            try token.start()
            XCTAssertEqual(states.states, [.muted])
            func poll(_ label: String, _ frame: Int) async {
                if scenario == "end" {
                    probe.configure([42: (label, frame)])
                    service.pollOnce()
                    return
                }
                let read = expectation(description: "Window \(scenario)")
                probe.onRead = { _ in read.fulfill() }
                probe.configure([42: (label, frame)])
                service.pollOnce()
                await fulfillment(of: [read], timeout: 2)
                probe.onRead = nil
            }
            if scenario == "end" { source.receive(42, data: page.event(2, "unknown", phase: "ended")) }
            await poll(scenario == "confirmed" ? "Turn on microphone" : "Turn off microphone", 1)
            await poll("Turn off microphone", scenario == "replacement" ? 2 : 1)
            XCTAssertEqual(states.states, [.muted], scenario)
            if scenario == "confirmed" {
                try await Task.sleep(for: .milliseconds(10))
                source.receive(42, data: page.event(2, "unmuted"))
                for _ in 0..<50 where states.states.count == 1 { try await Task.sleep(for: .milliseconds(5)) }
            } else {
                source.receive(42, data: BrowserMuteFixture().event(1, "unmuted", pinned: true))
                await poll("Turn off microphone", 1)
            }
            await token.stop()
            await service.shutdown()
            source.stop()
            if scenario == "end" { XCTAssertTrue(probe.visited.isEmpty) }
            XCTAssertEqual(states.states, scenario == "confirmed" ? [.muted, .unmuted] : [.muted], scenario)
        }
    }

    func testOnlyFreshCorroboratedNativeControlsCanRecoverAfterTheExtensionDisappears() async throws {
        for scenario in ["recover", "early", "noControls", "replaced", "lateBinding", "ended", "conflict", "manual"] {
            let clock = TileBindingClock()
            let origin = mach_absolute_time()
            let time: @Sendable () -> UInt64 = {
                origin + MeetingMicrophoneMuteMonitor.hostTime(nanoseconds: UInt64(clock.now * 1_000_000_000))
            }
            let page = BrowserMuteFixture()
            func evidence(_ key: BrowserMuteFixture, _ sequence: Int, ended: Bool = false) throws -> MeetingBrowserMuteSample {
                let packet = key.event(sequence, ended ? "unknown" : "muted", pinned: true, phase: ended ? "ended" : "connected")
                return try XCTUnwrap(MeetingBrowserMuteSample(
                    pid: 42, signal: JSONDecoder().decode(MeetingBrowserSignal.self, from: packet),
                    data: packet, received: time()
                ))
            }
            let probe = BindingProbe(bundle: BrowserMuteFixture.chrome, url: "https://meet.google.com/abc-defg-hij",
                                     leave: "Leave call", hostTime: time)
            let gate = MeetingMicrophonePrivacyGate(configuration: .init(admissionPolicy: .latchedTransitions),
                                                   hostTime: time, automaticWatchdog: false)
            let states = BindingStates([])
            let control = MeetingMicrophoneRecordingControl(gate: gate, hostTime: time, publish: { states.appendState($0) })
            let observer = MeetingModuleMicrophoneObserver(
                application: .init(bundleIdentifier: BrowserMuteFixture.chrome, processID: 42, displayName: "Chrome"),
                snapshot: MeetingCommunicationModuleHost.snapshot, probe: probe, hostTime: time,
                handler: { control.observe($0) }
            )
            func poll(_ label: String?, frame: Int = 1) async {
                let read = expectation(description: "Read the observed call \(scenario)")
                probe.onRead = { _ in read.fulfill() }
                probe.configure(label.map { [42: ($0, frame)] } ?? [:])
                observer.requestPoll()
                await fulfillment(of: [read], timeout: 2)
                probe.onRead = nil
            }
            observer.start(browser: try evidence(page, 1))
            XCTAssertEqual(states.states.last, .muted)
            clock.set(0.2)
            await poll(scenario == "lateBinding" ? nil : "Turn on microphone")
            // onRead is called after the probe queues its answer. A second
            // poll proves the observer processed the first on the live clock.
            await poll(scenario == "lateBinding" ? nil : "Turn on microphone")
            if scenario == "ended" { observer.receiveBrowser(try evidence(page, 2, ended: true)) }
            if scenario == "manual" { control.setManuallyMuted(true) }
            clock.set(scenario == "early" ? 9.99 : 11)
            if scenario == "conflict" { observer.receiveBrowser(try evidence(BrowserMuteFixture(), 1)) }
            XCTAssertNotEqual(states.states.last, .unmuted, "Elapsed time cannot grant microphone access")
            if scenario == "ended" {
                probe.configure([42: ("Turn off microphone", 1)])
                observer.requestPoll()
            } else {
                await poll(scenario == "noControls" ? nil : "Turn off microphone", frame: scenario == "replaced" ? 2 : 1)
            }
            await observer.stop()
            if scenario == "ended" { XCTAssertEqual(probe.visited, [42, 42]) }
            let expected: MeetingMicrophoneMuteState = scenario == "manual" ? .manuallyMuted : scenario == "recover" ? .unmuted : .muted
            XCTAssertEqual(states.states.last, expected, scenario)
            control.finish()
            await gate.stop()
        }
    }

    @MainActor
    func testVerifiedRoomKeepsFollowingBothPageTransitionsWithoutVisibleAX() async throws {
        let page = BrowserMuteFixture()
        let source = MeetingBrowserSignals(transport: nil)
        let initial = expectation(description: "Initial muted page is respected")
        let resumed = expectation(description: "The pinned room can resume behind another tab")
        let muted = expectation(description: "Hidden tab mute")
        let final = expectation(description: "Hidden tab resumes after conflict clears")
        let bound = expectation(description: "The current AX room confirms the page")
        let states = BindingStates([initial, resumed, muted, final])
        let probe = BindingProbe(bundle: BrowserMuteFixture.chrome, url: "https://meet.google.com/abc-defg-hij", leave: "Leave call")
        probe.configure([42: ("Turn on microphone", 1)])
        let service = MeetingCallObservationService(
            automaticScheduling: false,
            browserSignals: source,
            microphoneFactory: { app, _, report, handler in
                MeetingModuleMicrophoneObserver(application: app, snapshot: MeetingCommunicationModuleHost.snapshot, probe: probe,
                                                onStatus: report, handler: handler)
            },
            keyListenerFactory: { _ in BrowserMuteFixture.Keys() }
        )
        source.start {}
        source.receive(42, data: page.event(1, "muted"))
        let observation = service.makeMicrophoneObservation(
            application: .init(bundleIdentifier: BrowserMuteFixture.chrome, processID: 42, displayName: "Chrome"),
            onStatus: { if case .bound = $0 { bound.fulfill() } },
            handler: { states.append($0) }
        )
        try observation.start()
        XCTAssertEqual(states.states, [.muted])
        service.pollOnce()
        await fulfillment(of: [initial, bound], timeout: 2)
        probe.unavailablePID = 42
        source.stop() // Auto detection was disabled. A live recording still owns its listener.
        try await Task.sleep(for: .milliseconds(8))
        source.receive(42, data: page.event(2, "unmuted"))
        await fulfillment(of: [resumed], timeout: 2)
        source.receive(42, data: page.event(3, "muted"))
        await fulfillment(of: [muted], timeout: 2)
        let other = BrowserMuteFixture()
        source.receive(42, data: other.event(1, "unmuted", pinned: true))
        source.receive(42, data: page.event(4, "unmuted"))
        source.receive(42, data: page.event(3, "unmuted"))
        source.receive(42, data: other.event(2, "unknown", phase: "ended"))
        source.receive(42, data: page.event(5, "unmuted", delay: 2_000))
        source.receive(23, data: page.event(6, "unmuted"))
        try await Task.sleep(for: .milliseconds(25))
        XCTAssertEqual(states.states, [.muted, .unmuted, .muted])
        source.receive(42, data: page.event(6, "unmuted"))
        await fulfillment(of: [final], timeout: 2)
        await observation.stop()
        source.receive(42, data: page.event(7, "muted"))
        XCTAssertEqual(source.evidence(for: 42), .absent)
        XCTAssertEqual(states.states, [.muted, .unmuted, .muted, .unmuted])
        await service.shutdown()
    }

    /// macOS hid the call window for a whole call on 2026-12-29: one early mute silenced the rest of the recording.
    @MainActor
    func testUnconfirmedPageTakesBackOnlyItsOwnMuteWhenTheCallWindowIsNeverReadable() async throws {
        for scenario in ["same", "quick", "silent", "stale", "otherPage", "secondCall", "ended"] {
            let call = ReopenedCallFixture(self)
            call.start("muted")
            await call.poll()
            XCTAssertEqual(call.changes.last, .muted, scenario)
            call.clock.set(5)
            switch scenario {
            case "stale":
                // Delivered after the unmute has lost its freshness.
                let packet = call.page.event(2, "unmuted")
                let sample = try XCTUnwrap(MeetingBrowserMuteSample(
                    pid: 42, signal: JSONDecoder().decode(MeetingBrowserSignal.self, from: packet), data: packet, received: call.host()
                ))
                call.clock.set(6)
                call.observer.receiveBrowser(sample)
            case "otherPage":
                call.source.receive(42, data: BrowserMuteFixture(konturRoom: call.page.room).event(1, "unmuted"))
            case "secondCall":
                call.source.receive(42, data: BrowserMuteFixture(konturRoom: "other/sample-room").event(1, "unmuted"))
                call.source.receive(42, data: call.page.event(2, "unmuted"))
            case "ended":
                call.source.receive(42, data: call.page.event(2, "unknown", phase: "ended"))
                call.source.receive(42, data: call.page.event(3, "unmuted"))
            case "quick", "silent":
                // The window goes first, and a page that was silent for long has to report twice.
                call.clock.set(scenario == "quick" ? 1 : 12)
                call.source.receive(42, data: call.page.event(2, "unmuted"))
                await call.poll()
                await call.poll()
                XCTAssertEqual(call.changes.last, .muted, scenario)
                call.clock.set(call.clock.now + 4)
                call.source.receive(42, data: call.page.event(3, "unmuted"))
                await call.poll()
                await call.poll()
                XCTAssertEqual(call.changes.last, .unmuted, scenario)
                await call.finish()
                continue
            default:
                call.source.receive(42, data: call.page.event(2, "unmuted"))
            }
            if scenario == "ended" {
                // The window of an ended call is not read any more.
                try await Task.sleep(for: .milliseconds(50))
            } else {
                await call.poll()
                await call.poll()
            }
            guard scenario == "same" else {
                XCTAssertEqual(call.changes.last, .muted, scenario)
                await call.finish()
                continue
            }
            XCTAssertEqual(call.changes.last, .unmuted)
            // The user mutes and unmutes all through the call, and the window stays unreadable.
            for (index, state) in ["muted", "unmuted", "muted", "unmuted"].enumerated() {
                call.clock.set(Double(8 + 3 * index))
                call.source.receive(42, data: call.page.event(3 + index, state))
                await call.poll()
                await call.poll()
                XCTAssertEqual(call.changes.last, state == "muted" ? .muted : .unmuted, "Change \(index)")
            }
            // A second call tab takes away the right to open the microphone, never the duty to close it.
            call.clock.set(20)
            call.source.receive(42, data: BrowserMuteFixture(konturRoom: "other/sample-room").event(1, "unmuted"))
            call.source.receive(42, data: call.page.event(7, "muted"))
            await call.poll()
            await call.poll()
            XCTAssertEqual(call.changes.last, .muted, "The mute counts beside another call")
            call.clock.set(23)
            call.source.receive(42, data: call.page.event(8, "unmuted"))
            await call.poll()
            await call.poll()
            XCTAssertEqual(call.changes.last, .muted, "The unmute waits until the other call is gone")
            await call.finish()
        }
    }

    @MainActor
    func testPageCannotAdoptAPriorWindowMuteEvenBySelectingTheSameRoom() async {
        for selected in [false, true] {
            let call = ReopenedCallFixture(self)
            call.start(nil)
            call.clock.set(0.1)
            await call.poll("Turn on microphone")
            await call.poll()
            XCTAssertEqual(call.changes, [.unmuted, .muted])
            // A tab for the same room appears after the window closed admission.
            // Neither its first mute nor a repeated heartbeat closed the gate.
            for sequence in 1...2 {
                call.clock.set(Double(sequence))
                call.source.receive(42, data: call.page.event(sequence, "muted", pinned: selected))
                await call.poll()
            }
            call.clock.set(5)
            call.source.receive(42, data: call.page.event(3, "unmuted", pinned: selected))
            await call.poll()
            await call.poll("Turn off microphone", frame: 2)
            await call.poll()
            XCTAssertEqual(call.changes, [.unmuted, .muted], "The same URL does not prove a document")
            call.clock.set(5.1)
            await call.poll("Turn off microphone")
            await call.poll()
            XCTAssertEqual(call.changes, [.unmuted, .muted, .unmuted], "The original window and page agree")
            await call.finish()
        }
    }

    @MainActor
    func testWindowMuteDuringUnconfirmedPageVetoStillRequiresAgreement() async {
        for muteOnly in [false, true] {
            let call = ReopenedCallFixture(self)
            call.start("muted")
            call.clock.set(0.1)
            await call.poll("Turn off microphone")
            await call.poll()
            call.clock.set(0.3)
            call.source.receive(42, data: call.page.event(2, "unmuted"))
            await call.poll("Turn on microphone", muteOnly: muteOnly)
            await call.poll()
            call.clock.set(5)
            call.source.receive(42, data: call.page.event(3, "unmuted"))
            await call.poll()
            XCTAssertEqual(call.changes, [.unmuted, .muted])
            call.clock.set(5.1)
            await call.poll("Turn off microphone")
            await call.poll()
            XCTAssertEqual(call.changes, [.unmuted, .muted, .unmuted])
            await call.finish()
        }
    }

    @MainActor
    func testPendingPageRecheckIsNotASecondReportOrANewUnmute() async {
        for time in [1.9, 12.0] {
            let call = ReopenedCallFixture(self)
            call.start("muted")
            call.clock.set(time)
            call.source.receive(42, data: call.page.event(2, "unmuted"))
            await call.poll()
            call.clock.set(time + 0.2)
            await call.poll("Turn on microphone")
            await call.poll()
            XCTAssertEqual(call.changes, [.unmuted, .muted], "No transient grant on a contradictory window read")
            await call.finish()
        }
    }

    @MainActor
    func testHiddenPageThatRestoredAudioStillClosesItWhenAnUnconfirmedTabAppears() async {
        for room in ["other/new-room", "team/sample-room"] {
            let call = ReopenedCallFixture(self)
            call.start("muted")
            await call.poll()
            call.clock.set(3)
            call.source.receive(42, data: call.page.event(2, "unmuted"))
            await call.poll()
            XCTAssertEqual(call.changes.last, .unmuted)
            call.clock.set(3.1)
            call.source.receive(42, data: call.page.event(3, "unknown", phase: "unknown"))
            await call.poll()
            let other = BrowserMuteFixture(konturRoom: room)
            call.clock.set(3.2)
            call.source.receive(42, data: other.event(1, "unmuted"))
            // Let B reach the observer while it is the sole visible page.
            await call.poll()
            call.clock.set(3.3)
            call.source.receive(42, data: call.page.event(4, "muted"))
            await call.poll()
            XCTAssertEqual(call.changes.last, .muted, "The original document still owns its mute")
            call.clock.set(6)
            call.source.receive(42, data: other.event(2, "unmuted"))
            await call.poll()
            XCTAssertEqual(call.changes.last, .muted)
            call.clock.set(6.1)
            call.source.receive(42, data: other.event(3, "unknown", phase: "ended"))
            await call.poll()
            call.clock.set(6.2)
            call.source.receive(42, data: call.page.event(5, "unmuted"))
            await call.poll()
            XCTAssertEqual(call.changes, [.unmuted, .muted, .unmuted, .muted, .unmuted])
            await call.finish()
        }
    }

    @MainActor
    func testOnlyAnEndedPageOrAnExplicitSelectionTransfersUnconfirmedMuteRecovery() async {
        for scenario in ["hidden", "ended", "selected"] {
            let call = ReopenedCallFixture(self)
            call.start("muted")
            await call.poll()
            call.clock.set(3)
            call.source.receive(42, data: call.page.event(2, "unmuted"))
            await call.poll()
            XCTAssertEqual(call.changes.last, .unmuted)
            call.clock.set(3.1)
            call.source.receive(42, data: call.page.event(3, "unknown", phase: scenario == "ended" ? "ended" : "unknown"))
            await call.poll()
            let second = BrowserMuteFixture(konturRoom: "other/second")
            call.clock.set(3.2)
            call.source.receive(42, data: second.event(1, "muted"))
            await call.poll()
            XCTAssertEqual(call.changes.last, .muted)
            call.clock.set(6)
            call.source.receive(42, data: second.event(2, "unmuted", pinned: scenario == "selected"))
            await call.poll()
            XCTAssertEqual(call.changes.last, scenario == "hidden" ? .muted : .unmuted, scenario)
            await call.finish()
        }
    }

    @MainActor
    func testEndingAnUnconfirmedCompetitorDoesNotRetireTheOriginalCall() async {
        for windowConfirms in [false, true] {
            let call = ReopenedCallFixture(self)
            call.start("muted")
            await call.poll()
            call.clock.set(3)
            call.source.receive(42, data: call.page.event(2, "unmuted"))
            await call.poll()
            call.clock.set(3.1)
            call.source.receive(42, data: call.page.event(3, "unknown", phase: "unknown"))
            await call.poll()
            let second = BrowserMuteFixture(konturRoom: "other/second")
            call.clock.set(3.2)
            call.source.receive(42, data: second.event(1, "muted"))
            await call.poll()
            XCTAssertEqual(call.changes.last, .muted)
            call.clock.set(3.3)
            call.source.receive(42, data: second.event(2, "unknown", phase: "ended"))
            await call.poll()
            XCTAssertEqual(call.changes.last, .muted, "Closing a different tab cannot resume recording")
            call.clock.set(5.6)
            call.source.receive(42, data: call.page.event(4, "unmuted"))
            await call.poll()
            XCTAssertEqual(call.changes.last, .muted, "A heartbeat alone cannot release the veto")
            call.clock.set(5.7)
            if windowConfirms {
                await call.poll("Turn off microphone")
            } else {
                call.source.receive(42, data: call.page.event(5, "unmuted", pinned: true))
            }
            await call.poll()
            XCTAssertEqual(call.changes, [.unmuted, .muted, .unmuted, .muted, .unmuted])
            await call.finish()
        }
    }

    @MainActor
    func testWindowCanVetoACompetingOpenWithoutPermanentlyClaimingTheCall() async {
        let call = ReopenedCallFixture(self)
        call.start("muted")
        await call.poll()
        call.clock.set(3)
        call.source.receive(42, data: call.page.event(2, "unmuted"))
        await call.poll()
        call.clock.set(3.1)
        call.source.receive(42, data: call.page.event(3, "unknown", phase: "unknown"))
        await call.poll()
        let other = BrowserMuteFixture(konturRoom: "other/second")
        call.clock.set(3.2)
        call.source.receive(42, data: other.event(1, "unmuted"))
        await call.poll("Turn on microphone", frame: 2, document: "https://other.ktalk.ru/second")
        await call.poll()
        XCTAssertEqual(call.changes, [.unmuted, .muted, .unmuted, .muted])
        call.clock.set(3.3)
        call.source.receive(42, data: other.event(2, "unmuted", pinned: true))
        await call.poll()
        XCTAssertEqual(call.changes.last, .muted, "Selection cannot cancel a native mute")
        call.clock.set(3.4)
        call.source.receive(42, data: other.event(3, "unknown", phase: "ended"))
        await call.poll()
        call.clock.set(5.7)
        call.source.receive(42, data: call.page.event(4, "unmuted"))
        await call.poll("Turn off microphone")
        await call.poll()
        XCTAssertEqual(call.changes, [.unmuted, .muted, .unmuted, .muted, .unmuted])
        await call.finish()
    }

    @MainActor
    func testEndingHiddenPageCannotTurnADisputedWindowMuteIntoAThirdWindowsGrant() async {
        let call = ReopenedCallFixture(self)
        call.start("muted")
        await call.poll()
        call.clock.set(3)
        call.source.receive(42, data: call.page.event(2, "unmuted"))
        await call.poll()
        call.clock.set(3.1)
        call.source.receive(42, data: call.page.event(3, "unknown", phase: "unknown"))
        await call.poll()
        let second = BrowserMuteFixture(konturRoom: "other/second")
        let url = "https://other.ktalk.ru/second"
        call.clock.set(3.2)
        call.source.receive(42, data: second.event(1, "unmuted"))
        await call.poll("Turn on microphone", frame: 2, document: url)
        await call.poll()
        XCTAssertEqual(call.changes, [.unmuted, .muted, .unmuted, .muted])
        call.clock.set(3.3)
        call.source.receive(42, data: call.page.event(4, "unknown", phase: "ended"))
        await call.poll()
        call.clock.set(5.5)
        await call.poll("Turn off microphone", frame: 3, document: "https://third.ktalk.ru/foreign")
        await call.poll()
        XCTAssertEqual(call.changes.last, .muted, "The first page ending does not resolve another window's mute")
        call.clock.set(5.7)
        call.source.receive(42, data: second.event(2, "unmuted", pinned: true))
        await call.poll()
        XCTAssertEqual(call.changes.last, .muted, "Selection alone cannot undo a disputed mute")
        await call.poll("Turn off microphone", frame: 2, document: url)
        await call.poll()
        XCTAssertEqual(call.changes, [.unmuted, .muted, .unmuted, .muted, .unmuted])
        await call.finish()
    }

    @MainActor
    func testCompetitorCannotClaimAWindowOnContradictionOrAfterLeavingDuringARead() async throws {
        for scenario in ["conflict", "pin", "leftDuringRead", "duplicate", "confirmed"] {
            let call = ReopenedCallFixture(self)
            call.start("muted")
            await call.poll()
            call.clock.set(3)
            call.source.receive(42, data: call.page.event(2, "unmuted"))
            await call.poll()
            call.clock.set(3.1)
            call.source.receive(42, data: call.page.event(3, "unknown", phase: "unknown"))
            await call.poll()

            let duplicate = scenario == "duplicate"
            let other = BrowserMuteFixture(konturRoom: duplicate ? call.page.room : "other/second")
            let url = duplicate ? call.probe.url : "https://other.ktalk.ru/second"
            call.clock.set(3.2)
            call.source.receive(42, data: other.event(1, "muted"))
            await call.poll()
            XCTAssertEqual(call.changes, [.unmuted, .muted, .unmuted, .muted])
            call.clock.set(3.25)
            let left = other.event(2, "unknown", phase: "ended")
            if scenario == "leftDuringRead" || duplicate {
                let sample = try XCTUnwrap(MeetingBrowserMuteSample(
                    pid: 42, signal: JSONDecoder().decode(MeetingBrowserSignal.self, from: left), data: left, received: call.host()
                ))
                call.probe.beforeAnswer = { [observer = call.observer] in observer.receiveBrowser(sample) }
            }
            let agrees = scenario == "confirmed"
            await call.poll(agrees ? "Turn on microphone" : "Turn off microphone", frame: 2, document: url)
            call.probe.beforeAnswer = nil
            await call.poll()
            XCTAssertEqual(call.changes.last, .muted, scenario)
            call.clock.set(3.3)
            if agrees {
                // A genuine pair may transfer the call. Its next unmute must work without a window.
                call.source.receive(42, data: other.event(2, "unmuted"))
            } else {
                call.source.receive(42, data: left)
                await call.poll()
                call.clock.set(5.7)
                call.source.receive(42, data: call.page.event(4, "unmuted", pinned: scenario == "pin" || scenario == "leftDuringRead"))
                if scenario == "conflict" || duplicate { await call.poll("Turn off microphone") }
            }
            await call.poll()
            XCTAssertEqual(call.changes, [.unmuted, .muted, .unmuted, .muted, .unmuted], scenario)
            await call.finish()
        }
    }

    @MainActor
    func testSilentSelfRestoredPageStillAllowsNativeMuteAndRecovery() async {
        for sameRoom in [true, false] {
            let call = ReopenedCallFixture(self)
            call.start("muted")
            await call.poll()
            call.clock.set(3)
            call.source.receive(42, data: call.page.event(2, "unmuted"))
            await call.poll()
            XCTAssertEqual(call.changes, [.unmuted, .muted, .unmuted])
            // The positive expired. The original room can bind now. A new
            // native room is eligible only after the browser has gone quiet.
            let next = sameRoom ? "https://team.ktalk.ru/sample-room" : "https://other.ktalk.ru/second"
            call.clock.set(sameRoom ? 4 : 14)
            await call.poll("Turn on microphone", document: next)
            await call.poll()
            XCTAssertEqual(call.changes.last, .muted)
            call.clock.set(sameRoom ? 5 : 15)
            await call.poll("Turn off microphone", document: next)
            await call.poll()
            XCTAssertEqual(call.changes, [.unmuted, .muted, .unmuted, .muted, .unmuted])
            await call.finish()
        }
    }

    @MainActor
    func testOtherRoomCannotDisplaceTheHiddenPagesNextMute() async {
        let call = ReopenedCallFixture(self)
        call.start(nil)
        call.clock.set(0.1)
        await call.poll("Turn off microphone")
        await call.poll()
        // The window names A, then vanishes before the first extension message.
        call.clock.set(0.2)
        call.source.receive(42, data: call.page.event(1, "unmuted"))
        await call.poll()
        call.clock.set(0.3)
        call.source.receive(42, data: call.page.event(2, "unknown", phase: "unknown"))
        let other = BrowserMuteFixture(konturRoom: "other/sample-room")
        call.clock.set(0.4)
        call.source.receive(42, data: other.event(1, "unmuted"))
        await call.poll()
        call.clock.set(0.5)
        call.source.receive(42, data: call.page.event(3, "muted"))
        await call.poll()
        XCTAssertEqual(call.changes, [.unmuted, .muted])
        call.clock.set(3)
        call.source.receive(42, data: call.page.event(4, "unmuted"))
        await call.poll()
        XCTAssertEqual(call.changes.last, .muted, "B is still connected")
        call.source.receive(42, data: other.event(2, "unknown", phase: "ended"))
        call.clock.set(4)
        call.source.receive(42, data: call.page.event(5, "unmuted"))
        await call.poll()
        XCTAssertEqual(call.changes.last, .unmuted, "A is alone and can release its own mute")
        await call.finish()
    }

    @MainActor
    func testUnconfirmedPageRestoresItsOwnMuteWithoutOverridingManualPause() async {
        let call = ReopenedCallFixture(self)
        call.start(nil)
        call.clock.set(0.1)
        await call.poll("Turn off microphone")
        await call.poll()
        call.clock.set(1)
        call.source.receive(42, data: call.page.event(1, "muted"))
        await call.poll()
        call.setManualMute(true)
        call.clock.set(4)
        call.source.receive(42, data: call.page.event(2, "unmuted"))
        await call.poll()
        XCTAssertEqual(call.changes, [.unmuted, .muted, .manuallyMuted])
        call.clock.set(4.1)
        call.setManualMute(false)
        XCTAssertEqual(call.changes.last, .unmuted)
        await call.finish()
    }

    /// The old page can never report an unmute. Its successor in the same room takes over once the window agrees.
    @MainActor
    func testReloadedOrRejoinedPageRestoresTheMicrophoneOnlyWithTheCallWindow() async throws {
        for scenario in ["reload", "rejoin", "endedDuringRead", "lostUnload", "stillMuted", "noWindow", "otherRoom", "secondCall"] {
            let call = ReopenedCallFixture(self)
            let page = call.page
            call.start("muted")
            call.clock.set(0.1)
            await call.poll("Turn on microphone")
            await call.poll()
            XCTAssertEqual(call.changes, [.unmuted, .muted], scenario)

            call.clock.set(0.2)
            let left = page.event(2, "unknown", phase: ["rejoin", "endedDuringRead"].contains(scenario) ? "ended" : "unknown")
            if scenario == "endedDuringRead" {
                let sample = try XCTUnwrap(MeetingBrowserMuteSample(
                    pid: 42, signal: JSONDecoder().decode(MeetingBrowserSignal.self, from: left), data: left, received: call.host()
                ))
                call.probe.beforeAnswer = { [observer = call.observer] in observer.receiveBrowser(sample) }
                await call.poll("Turn on microphone")
                call.probe.beforeAnswer = nil
            }
            if scenario != "lostUnload" { call.source.receive(42, data: left) }
            // The end of a call is evidence of its own time, so it has to be read before the clock moves on.
            try await Task.sleep(for: .milliseconds(20))
            if scenario == "secondCall" {
                call.source.receive(42, data: BrowserMuteFixture(konturRoom: "other/sample-room").event(1, "unmuted"))
            }
            let next = BrowserMuteFixture(konturRoom: scenario == "otherRoom" ? "team/other-room" : page.room)
            // A page whose last message was lost is gone once its heartbeats have expired.
            let time = scenario == "lostUnload" ? 11.0 : 0.3
            call.clock.set(time)
            call.source.receive(42, data: next.event(1, scenario == "stillMuted" ? "muted" : "unmuted", pinned: true))
            await call.poll()
            XCTAssertEqual(call.changes, [.unmuted, .muted], "The page alone never opens the microphone: \(scenario)")
            if scenario != "noWindow" {
                await call.poll(scenario == "stillMuted" ? "Turn on microphone" : "Turn off microphone", frame: 2)
                await call.poll()
            }
            if scenario == "stillMuted" {
                XCTAssertEqual(call.changes, [.unmuted, .muted])
                call.clock.set(time + 0.2)
                call.source.receive(42, data: next.event(2, "unmuted", pinned: true))
                await call.poll()
            }
            let opens = !["noWindow", "otherRoom", "secondCall"].contains(scenario)
            XCTAssertEqual(call.changes, opens ? [.unmuted, .muted, .unmuted] : [.unmuted, .muted], scenario)
            if opens {
                call.clock.set(time + 0.4)
                call.source.receive(42, data: next.event(3, "muted", pinned: true))
                await call.poll()
                XCTAssertEqual(call.changes.last, .muted, "The new page keeps closing the microphone: \(scenario)")
            }
            await call.finish()
        }
    }

    /// Two tabs can show one room. The first tab was only hidden, so its mute must still close the microphone.
    @MainActor
    func testReturningPageTakesItsCallBackFromAnotherTabOfTheSameRoom() async {
        let call = ReopenedCallFixture(self)
        call.start("unmuted")
        call.clock.set(0.1)
        await call.poll("Turn off microphone")
        await call.poll()
        call.source.receive(42, data: call.page.event(2, "unknown", phase: "unknown"))
        call.clock.set(0.2)
        let other = BrowserMuteFixture(konturRoom: call.page.room)
        call.source.receive(42, data: other.event(1, "unmuted"))
        await call.poll("Turn off microphone", frame: 2)
        await call.poll()
        XCTAssertEqual(call.changes, [.unmuted])

        call.clock.set(0.3)
        call.source.receive(42, data: call.page.event(3, "muted"))
        await call.poll()
        XCTAssertEqual(call.changes, [.unmuted, .muted])
        call.clock.set(0.4)
        call.source.receive(42, data: other.event(2, "unmuted"))
        await call.poll("Turn off microphone", frame: 2)
        await call.poll()
        XCTAssertEqual(call.changes, [.unmuted, .muted], "The other tab cannot reopen it")
        await call.finish()
    }

    /// The hidden first tab comes back unmuted. The tab that carries the call now must still close the microphone.
    @MainActor
    func testReturningUnmutedPageDoesNotHideAMuteOnTheCurrentPage() async {
        let call = ReopenedCallFixture(self)
        call.start("unmuted")
        call.clock.set(0.1)
        await call.poll("Turn off microphone")
        await call.poll()
        call.source.receive(42, data: call.page.event(2, "unknown", phase: "unknown"))
        call.clock.set(0.2)
        let current = BrowserMuteFixture(konturRoom: call.page.room)
        call.source.receive(42, data: current.event(1, "unmuted"))
        await call.poll("Turn off microphone", frame: 2)
        await call.poll()

        call.clock.set(0.3)
        call.source.receive(42, data: call.page.event(3, "unmuted"))
        await call.poll()
        call.clock.set(0.4)
        call.source.receive(42, data: current.event(2, "muted"))
        await call.poll()
        XCTAssertEqual(call.changes, [.unmuted, .muted])
        await call.finish()
    }

    /// The reloaded page is not confirmed by a window yet, and another tab is in a call of its own.
    @MainActor
    func testMuteOnTheReloadedPageClosesTheMicrophoneBesideAnotherCall() async {
        let call = ReopenedCallFixture(self)
        call.start("unmuted")
        call.clock.set(0.1)
        await call.poll("Turn off microphone")
        await call.poll()
        call.source.receive(42, data: call.page.event(2, "unknown", phase: "unknown"))
        call.clock.set(0.2)
        let next = BrowserMuteFixture(konturRoom: call.page.room)
        call.source.receive(42, data: next.event(1, "unmuted"))
        call.source.receive(42, data: BrowserMuteFixture(konturRoom: "other/sample-room").event(1, "unmuted"))
        await call.poll()
        XCTAssertEqual(call.changes, [.unmuted])
        call.clock.set(0.3)
        call.source.receive(42, data: next.event(2, "muted"))
        await call.poll()
        XCTAssertEqual(call.changes, [.unmuted, .muted])
        await call.finish()
    }

    /// Without a selected browser the new page still closes the microphone before any window is read.
    @MainActor
    func testMuteOnTheReloadedPageClosesTheMicrophoneAtOnceWhenAllSourcesAreRecorded() async {
        let call = ReopenedCallFixture(self, selectsBrowser: false)
        call.start("unmuted")
        call.clock.set(0.1)
        await call.poll("Turn off microphone")
        await call.poll()
        call.source.receive(42, data: call.page.event(2, "unknown", phase: "unknown"))
        call.clock.set(0.2)
        // Another room is a different call. It neither closes nor opens this one.
        call.source.receive(42, data: BrowserMuteFixture(konturRoom: "other/sample-room").event(1, "muted"))
        await call.poll()
        XCTAssertEqual(call.changes, [.unmuted])
        call.clock.set(11)
        call.source.receive(42, data: BrowserMuteFixture(konturRoom: call.page.room).event(1, "muted"))
        await call.poll()
        XCTAssertEqual(call.changes, [.unmuted, .muted])
        await call.finish()
    }

    @MainActor
    func testKonturTalkFollowsOnlyFreshTransitionsFromTheWindowConfirmedPage() async {
        let clock = TileBindingClock()
        let origin = mach_absolute_time()
        let host: @Sendable () -> UInt64 = {
            origin + MeetingMicrophoneMuteMonitor.hostTime(nanoseconds: UInt64(clock.now * 1_000_000_000))
        }
        let source = MeetingBrowserSignals(transport: nil, hostTime: host, now: { clock.now })
        let page = BrowserMuteFixture(konturRoom: "team/sample-room")
        let probe = BindingProbe(
            bundle: BrowserMuteFixture.chrome,
            url: "https://team.ktalk.ru/sample-room",
            leave: "Leave meeting",
            hostTime: host
        )
        let chrome = MeetingApplicationIdentity(bundleIdentifier: probe.bundle, processID: 42, displayName: "Chrome")
        let states = BindingStates([])
        let gate = MeetingMicrophonePrivacyGate(
            configuration: .init(admissionPolicy: .latchedTransitions),
            hostTime: host,
            automaticWatchdog: false
        )
        let control = MeetingMicrophoneRecordingControl(gate: gate, hostTime: host, publish: states.appendState)
        let observer = MeetingModuleMicrophoneObserver(
            application: chrome,
            snapshot: MeetingCommunicationModuleHost.snapshot,
            probe: probe,
            hostTime: host,
            handler: control.observe
        )
        // An empty probe drains prior events on the observer queue without
        // supplying native controls while the tab is in the background.
        func poll(_ label: String? = nil, frame: Int = 1) async {
            let read = expectation(description: "Kontur Talk window read")
            probe.configure(label.map { [42: ($0, frame)] } ?? [:])
            probe.onRead = { _ in read.fulfill() }
            observer.requestPoll()
            await fulfillment(of: [read], timeout: 2)
            probe.onRead = nil
        }

        let id = UUID()
        source.start {}
        source.receive(42, data: page.event(1, "muted"))
        let initial = source.observeMicrophone(id: id, application: chrome) { observer.receiveBrowser($0) }
        observer.start(browser: initial)
        XCTAssertEqual(states.states.last, .muted)
        clock.set(0.1)
        await poll("Turn on microphone")
        await poll()

        clock.set(0.2)
        let other = BrowserMuteFixture(konturRoom: "other/sample-room")
        source.receive(42, data: other.event(1, "unmuted", pinned: true))
        source.receive(42, data: page.event(2, "unmuted"))
        source.receive(42, data: other.event(2, "unknown", phase: "ended"))
        source.receive(42, data: page.event(3, "unmuted", delay: 1_000))
        await poll()
        XCTAssertEqual(states.states, [.unmuted, .muted])

        clock.set(0.3)
        source.receive(42, data: page.event(4, "unmuted"))
        await poll()
        clock.set(0.4)
        source.receive(42, data: page.event(5, "muted"))
        await poll()
        XCTAssertEqual(states.states, [.unmuted, .muted, .unmuted, .muted])

        // Even after expiry, neither a new document at the same URL nor
        // a fresh session for that room inherits the original binding.
        clock.set(11)
        await poll("Turn off microphone", frame: 2)
        await poll()
        source.receive(42, data: BrowserMuteFixture(konturRoom: page.room).event(1, "unmuted", pinned: true))
        await observer.stop()
        source.removeMicrophone(id: id)
        source.stop()
        control.finish()
        await gate.stop()
        XCTAssertEqual(states.states, [.unmuted, .muted, .unmuted, .muted])
    }

    @MainActor
    func testReopenedPageWithSameURLMustReconfirmTheOriginalAXDocument() async throws {
        let page = BrowserMuteFixture()
        let source = MeetingBrowserSignals(transport: nil)
        let probe = BindingProbe(bundle: BrowserMuteFixture.chrome, url: "https://meet.google.com/abc-defg-hij", leave: "Leave call")
        let started = expectation(description: "Native setup")
        let muted = expectation(description: "AX button is muted")
        let states = BindingStates([started, muted])
        let service = MeetingCallObservationService(
            automaticScheduling: false,
            browserSignals: source,
            microphoneFactory: { app, _, _, handler in
                MeetingModuleMicrophoneObserver(application: app, snapshot: MeetingCommunicationModuleHost.snapshot, probe: probe, handler: handler)
            },
            keyListenerFactory: { _ in BrowserMuteFixture.Keys() }
        )
        let token = service.makeMicrophoneObservation(
            application: .init(bundleIdentifier: BrowserMuteFixture.chrome, processID: 42, displayName: "Chrome"),
            handler: { states.append($0) }
        )
        probe.configure([42: ("Turn on microphone", 1)])
        try token.start()
        service.pollOnce()
        await fulfillment(of: [started, muted], timeout: 2)
        try await Task.sleep(for: .milliseconds(15))
        probe.configure([42: ("Turn off microphone", 2)])
        source.receive(42, data: page.event(1, "unmuted"))
        service.pollOnce()
        source.receive(42, data: page.event(2, "unmuted"))
        await token.stop()
        XCTAssertEqual(states.states, [.unmuted, .muted])
        await service.shutdown()
    }

    @MainActor
    func testFreshHeartbeatCanRecoverDelayedUnmuteButNeverAfterEnd() async throws {
        let page = BrowserMuteFixture("yandex-telemost")
        let source = MeetingBrowserSignals(transport: nil)
        let started = expectation(description: "Pinned muted")
        let opened = expectation(description: "Later fresh confirmation opens")
        let closed = expectation(description: "End closes")
        let states = BindingStates([started, opened, closed])
        let service = MeetingCallObservationService(
            automaticScheduling: false,
            browserSignals: source,
            keyListenerFactory: { _ in BrowserMuteFixture.Keys() }
        )
        source.start {}
        source.receive(42, data: page.event(1, "muted", pinned: true, delay: 250))
        let token = service.makeMicrophoneObservation(
            application: .init(bundleIdentifier: BrowserMuteFixture.chrome, processID: 42, displayName: "Chrome"),
            handler: { states.append($0) }
        )
        try token.start()
        source.receive(42, data: page.event(2, "unmuted", delay: 180))
        try await Task.sleep(for: .milliseconds(25))
        XCTAssertEqual(states.states, [.muted])
        source.receive(42, data: page.event(3, "unmuted"))
        await fulfillment(of: [started, opened], timeout: 2)
        source.receive(42, data: page.event(4, "unknown", phase: "ended"))
        await fulfillment(of: [closed], timeout: 2)
        source.receive(42, data: page.event(5, "unmuted"))
        source.receive(42, data: BrowserMuteFixture().event(1, "unmuted", pinned: true))
        await token.stop()
        XCTAssertEqual(states.states, [.muted, .unmuted, .muted])
        await service.shutdown()
        source.stop()
    }

    @MainActor
    func testUnrelatedChromeRoomCannotResumeRecordingForAnotherDocument() async throws {
        let source = MeetingBrowserSignals(transport: nil)
        let page = BrowserMuteFixture()
        let probe = BindingProbe(bundle: BrowserMuteFixture.chrome, url: "https://meet.google.com/dif-fere-ntx", leave: "Leave call")
        let started = expectation(description: "Initial native state")
        let muted = expectation(description: "Native mic disabled")
        let states = BindingStates([started, muted])
        let service = MeetingCallObservationService(
            automaticScheduling: false,
            browserSignals: source,
            microphoneFactory: { app, _, _, handler in
                MeetingModuleMicrophoneObserver(application: app, snapshot: MeetingCommunicationModuleHost.snapshot, probe: probe, handler: handler)
            },
            keyListenerFactory: { _ in BrowserMuteFixture.Keys() }
        )
        let observation = service.makeMicrophoneObservation(
            application: .init(bundleIdentifier: BrowserMuteFixture.chrome, processID: 42, displayName: "Chrome"),
            handler: { states.append($0) }
        )
        probe.configure([42: ("Turn on microphone", 1)])
        try observation.start()
        service.pollOnce()
        await fulfillment(of: [started, muted], timeout: 2)
        source.receive(42, data: page.event(1, "unmuted", pinned: true))
        await observation.stop()
        XCTAssertEqual(states.states, [.unmuted, .muted])
        await service.shutdown()
    }

    @MainActor
    func testOnlyAFreshPinnedCountFromTheSameConfirmedRoomCanSupportPairContext() async throws {
        let variants = ["meet", "telemost", "three", "presenting", "unknown", "unselected",
                        "stale", "active", "competing", "legacy", "overflow", "reconfirmed"]
        for variant in variants {
            let clock = TileBindingClock()
            let origin = mach_absolute_time()
            let host: @Sendable () -> UInt64 = {
                origin + MeetingMicrophoneMuteMonitor.hostTime(nanoseconds: UInt64(clock.now * 1_000_000_000))
            }
            let source = MeetingBrowserSignals(transport: nil, hostTime: host, now: { clock.now })
            let google = variant != "telemost"
            let page = BrowserMuteFixture(google ? "google-meet" : "yandex-telemost")
            let probe = BindingProbe(
                bundle: BrowserMuteFixture.chrome,
                url: google ? "https://meet.google.com/abc-defg-hij" : "https://telemost.yandex.ru/j/12345678901234",
                leave: google ? "Leave call" : "Выйти из встречи",
                hostTime: host
            )
            probe.configure([42: (google ? "Turn on microphone" : "Включить микрофон", 2)])
            let reads = (0...2).map { self.expectation(description: "Read \(variant) \($0)") }
            let names = MeetingCallSpeakerMonitor(sessionID: UUID(), clock: { clock.now }, readPage: { _, _, _ in
                let i = clock.recordRead() - 1
                if reads.indices.contains(i) { reads[i].fulfill() }
                return [.init(name: "Local", isOwn: true), .init(name: "Remote")]
            })
            let application = MeetingApplicationIdentity(bundleIdentifier: probe.bundle, processID: 42, displayName: "Chrome")
            let observer = MeetingModuleMicrophoneObserver(
                application: application,
                snapshot: MeetingCommunicationModuleHost.snapshot,
                probe: probe,
                speakers: names,
                hostTime: host,
                handler: { _ in }
            )
            let id = UUID()
            source.start {}
            let roster = try page.roster(
                1,
                pinned: variant != "unselected",
                count: variant == "three" ? 3 : 2,
                active: variant == "active" ? 1 : 0,
                sharing: variant == "presenting" ? "active" : variant == "unknown" ? "unknown" : "inactive"
            )
            source.receive(42, data: roster)
            let initial = source.observeMicrophone(id: id, application: application) { observer.receiveBrowser($0) }
            observer.start(browser: try XCTUnwrap(initial))
            for index in reads.indices {
                clock.set(Double(index) + (variant == "stale" ? 5 : 0.1))
                if index == 2 {
                    if variant == "competing" || variant == "reconfirmed" {
                        let second = BrowserMuteFixture()
                        source.receive(42, data: second.event(1, "muted"))
                        source.receive(42, data: second.event(2, "unknown", phase: "ended"))
                        if variant == "reconfirmed" {
                            source.receive(42, data: try page.roster(2, pinned: true, count: 2, active: 0, sharing: "inactive"))
                        }
                    } else if variant == "legacy" || variant == "overflow" {
                        for _ in 0..<(variant == "legacy" ? 1 : 24) {
                            let message = Data("""
                            {"version":1,"provider":"microsoft-teams","session":"\(UUID().uuidString)","sequence":1,
                            "phase":"connected","mute":"unmuted","sharing":"unknown","participants":null,"activeSpeakers":null}
                            """.utf8)
                            source.receive(variant == "legacy" ? 42 : 99, data: message)
                        }
                    }
                }
                observer.requestPoll()
                await fulfillment(of: [reads[index]], timeout: 2)
                await names.joinCurrentRead()
            }
            await observer.stop()
            await names.stop()
            let timeline = names.takeTimeline()
            XCTAssertEqual(timeline?.turns.first?.pairContext == true, ["meet", "telemost"].contains(variant), variant)
            source.removeMicrophone(id: id)
            source.stop()
        }
    }

    @MainActor
    func testEndedPageCannotReadNamesFromReopenedRoomBeforeFirstWindowProbe() async throws {
        for provider in ["google-meet", "yandex-telemost"] {
            for pinned in [true, false] {
                let page = BrowserMuteFixture(provider)
                let google = provider == "google-meet"
                let source = MeetingBrowserSignals(transport: nil)
                let probe = BindingProbe(
                    bundle: BrowserMuteFixture.chrome,
                    url: google ? "https://meet.google.com/abc-defg-hij" : "https://telemost.yandex.ru/j/12345678901234",
                    leave: google ? "Leave call" : "Выйти из встречи"
                )
                let time = TileBindingClock()
                let speakers = MeetingCallSpeakerMonitor(sessionID: UUID(), clock: { time.now }, readPage: { _, _, _ in
                    _ = time.recordRead()
                    return [.init(name: "Different call", isSpeaking: true)]
                })
                let application = MeetingApplicationIdentity(bundleIdentifier: probe.bundle, processID: 42, displayName: "Chrome")
                let states = BindingStates([])
                let observer = MeetingModuleMicrophoneObserver(
                    application: application,
                    snapshot: MeetingCommunicationModuleHost.snapshot,
                    probe: probe,
                    speakers: speakers,
                    handler: { states.append($0) }
                )
                let token = UUID()
                source.start {}
                source.receive(42, data: page.event(1, "muted", pinned: pinned))
                let initial = source.observeMicrophone(id: token, application: application) { observer.receiveBrowser($0) }
                observer.start(browser: try XCTUnwrap(initial))
                source.receive(42, data: page.event(2, "unknown", phase: "ended"))
                source.receive(42, data: BrowserMuteFixture(provider).event(1, "unmuted", pinned: true))
                probe.configure([42: (google ? "Turn off microphone" : "Выключить микрофон", 2)])
                observer.requestPoll()
                observer.requestPoll()
                await observer.stop()
                await speakers.joinCurrentRead()
                XCTAssertEqual(probe.visited, [], "The retired call must no longer probe the window")
                XCTAssertEqual(time.reads, 0)
                XCTAssertEqual(states.states, [.muted])
                await speakers.stop()
                XCTAssertNil(speakers.takeTimeline())
                source.removeMicrophone(id: token)
                source.stop()
            }
        }
    }

    @MainActor
    func testEndingTheBoundCallCancelsPendingNamesAndPreservesEarlierSpeech() async throws {
        let source = MeetingBrowserSignals(transport: nil)
        let page = BrowserMuteFixture()
        let application = MeetingApplicationIdentity(bundleIdentifier: BrowserMuteFixture.chrome, processID: 42, displayName: "Chrome")
        let clock = TileBindingClock()
        let names = MeetingCallSpeakerMonitor(sessionID: UUID(), clock: { clock.now })
        let states = BindingStates([])
        let observer = MeetingModuleMicrophoneObserver(
            application: application,
            snapshot: MeetingCommunicationModuleHost.snapshot,
            probe: BindingProbe(),
            speakers: names,
            handler: { states.append($0) }
        )
        let id = UUID()
        source.start {}
        source.receive(42, data: page.event(1, "unmuted", pinned: true))
        let initial = source.observeMicrophone(id: id, application: application) { observer.receiveBrowser($0) }
        observer.start(browser: try XCTUnwrap(initial))
        for second in 0...3 {
            clock.set(100 + Double(second))
            names.request { [.init(name: "Earlier", isSpeaking: true)] }
            await names.joinCurrentRead()
        }
        let started = AsyncStream<Void>.makeStream()
        let pending = AsyncStream<Void>.makeStream()
        clock.set(104)
        names.request {
            started.continuation.yield()
            for await _ in pending.stream { break }
            XCTAssertTrue(Task.isCancelled)
            return [.init(name: "Earlier", isSpeaking: true)]
        }
        for await _ in started.stream { break }
        source.receive(42, data: page.event(2, "unknown", phase: "ended"))
        // Drain only the microphone queue. The recorder still owns the speaker worker.
        await observer.stop()
        pending.continuation.finish()
        started.continuation.finish()
        await names.joinCurrentRead()
        names.setPaused(true)
        names.setPaused(false)
        clock.set(105)
        names.request { XCTFail("An ended room cannot start another speaker read"); return [] }
        await names.joinCurrentRead()
        await names.stop()
        XCTAssertEqual(names.takeTimeline()?.turns, [.init(name: "Earlier", start: 100, end: 103)])
        XCTAssertEqual(states.states, [.unmuted, .muted])
        source.removeMicrophone(id: id)
        source.stop()
    }

    func testCancelledSpeakerReadStopsBeforeTheNextAccessibilityQuery() async throws {
        let task = Task.detached {
            var reader = MeetingMuteControlLocator.Reader()
            let nodes = reader.nodesRemaining
            let attributes = reader.attributesRemaining
            let fixture = AXUIElementCreateApplication(999_999)
            withUnsafeCurrentTask { $0?.cancel() }
            XCTAssertThrowsError(try reader.visit()) { XCTAssertTrue($0 is CancellationError) }
            XCTAssertThrowsError(try reader.value(fixture, kAXTitleAttribute as String)) { XCTAssertTrue($0 is CancellationError) }
            XCTAssertEqual(reader.nodesRemaining, nodes)
            XCTAssertEqual(reader.attributesRemaining, attributes)
        }
        try await task.value
    }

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
