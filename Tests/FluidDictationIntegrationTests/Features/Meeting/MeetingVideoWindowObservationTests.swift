import AppKit
@testable import FluidVoice_Debug
import PichiCallObservation
import XCTest

@MainActor
final class MeetingVideoWindowObservationTests: XCTestCase {
    private typealias Fixture = MeetingVideoWindowFixture

    func testVideoAloneFindsTheWindowOnTheSlowScheduleAndEndsIt() async throws {
        let world = VideoWindowTestWorld(), service = self.service()
        world.show(["Leave"])
        let (observation, changes) = try self.observe(world, service)
        XCTAssertEqual(service.activeMicrophoneObservationCount, 0)
        XCTAssertFalse(service.hasDetectionDriver)
        XCTAssertEqual(service.pollingIntervalNanoseconds, 2_000_000_000)

        await self.run(service, from: 0, through: 0)
        XCTAssertEqual(changes.values, [.window(Fixture.window)])
        XCTAssertEqual(observation.status, .window(Fixture.window))

        observation.stop()
        XCTAssertNil(service.pollingIntervalNanoseconds)
        let requests = world.requests.count, lookups = world.lookups
        await self.run(service, from: 2, through: 60)
        observation.start()
        await self.run(service, from: 62, through: 120)
        XCTAssertEqual(world.requests.count, requests)
        XCTAssertEqual(world.lookups, lookups)
        XCTAssertNil(service.pollingIntervalNanoseconds)
        XCTAssertEqual(world.readerClears, 1)
        XCTAssertEqual(changes.values.count, 1)
    }

    func testTheSharedScheduleReachesTheObservationByItself() async throws {
        let world = VideoWindowTestWorld(), service = MeetingCallObservationService()
        world.show(["Leave"])
        let found = self.expectation(description: "window found")
        let observation = try MeetingVideoWindowObservation(service: service, application: nil, sources: world.sources()) { _ in found.fulfill() }
        observation.start()
        await self.fulfillment(of: [found], timeout: 5)
        XCTAssertEqual(observation.status, .window(Fixture.window))
        await service.shutdown()
    }

    func testSearchSlowsDownAfterHalfAMinuteAtAnyScheduleSpeed() async throws {
        for step in [2.0, 0.25] {
            let world = VideoWindowTestWorld(), service = self.service()
            let (observation, changes) = try self.observe(world, service)
            await self.run(service, from: 0, through: 29.75, step: step)
            XCTAssertEqual(world.requests.count, 15, "step \(step)")
            await self.run(service, from: 30, through: 120, step: step)
            XCTAssertEqual(world.requests.count, 25, "step \(step)")
            XCTAssertEqual(world.lookups, 25, "step \(step)")
            XCTAssertTrue(world.requests.allSatisfy { $0 == nil })
            XCTAssertEqual(changes.values, [])
            observation.stop()
        }
    }

    func testAFoundWindowIsOnlyCheckedByItsNumberEveryTenSeconds() async throws {
        let world = VideoWindowTestWorld(), service = self.service()
        world.show(["Leave"])
        let (observation, changes) = try self.observe(world, service)
        await self.run(service, from: 0, through: 0)
        world.show([])
        await self.run(service, from: 0.25, through: 60, step: 0.25)
        XCTAssertEqual(world.requests, [nil, 7, 7, 7, 7, 7, 7])
        XCTAssertEqual(world.windowChecks, 6)
        XCTAssertEqual(world.lookups, 1)
        XCTAssertEqual(changes.values, [.window(Fixture.window)])
        observation.stop()
    }

    func testAnEndedCallStartsTheSearchFromTheBeginning() async throws {
        let world = VideoWindowTestWorld(), service = self.service()
        let (observation, changes) = try self.observe(world, service)
        await self.run(service, from: 0, through: 48)
        world.show(["Leave"])
        await self.run(service, from: 50, through: 50)
        XCTAssertEqual(changes.values, [.window(Fixture.window)])
        world.show(["Join"])
        await self.run(service, from: 52, through: 60)
        XCTAssertEqual(changes.values, [.window(Fixture.window), .waiting])
        let requests = world.requests.count
        await self.run(service, from: 62, through: 90)
        XCTAssertEqual(world.requests.count, requests + 15)
        world.show(["Leave"])
        await self.run(service, from: 92, through: 102)
        XCTAssertEqual(changes.values, [.window(Fixture.window), .waiting, .window(Fixture.window)])
        observation.stop()
    }

    func testAWindowThatNoLongerExistsIsLostWithoutReadingButtons() async throws {
        let world = VideoWindowTestWorld(), service = self.service()
        world.show(["Leave"])
        let (observation, changes) = try self.observe(world, service)
        await self.run(service, from: 0, through: 0)
        world.windowExists = nil
        await self.run(service, from: 10, through: 10)
        XCTAssertEqual(changes.values, [.window(Fixture.window)])
        world.windowExists = false
        await self.run(service, from: 20, through: 20)
        XCTAssertEqual(changes.values, [.window(Fixture.window), .waiting])
        XCTAssertEqual(world.requests, [nil, 7])
        observation.stop()
    }

    func testAnUnansweredProgramPostponesTheChoiceButKeepsAFoundWindow() async throws {
        let world = VideoWindowTestWorld(), service = self.service()
        world.owners = [Fixture.owner(Fixture.calls, 42), Fixture.owner(Fixture.other, 50)]
        world.show(["Leave"])
        world.show(nil, processID: 50)
        let (observation, changes) = try self.observe(world, service)
        await self.run(service, from: 0, through: 4)
        XCTAssertEqual(changes.values, [])
        world.show(["Leave"], processID: 50)
        await self.run(service, from: 6, through: 6)
        XCTAssertEqual(changes.values, [])
        world.show([], processID: 50)
        await self.run(service, from: 8, through: 8)
        XCTAssertEqual(changes.values, [.window(Fixture.window)])
        world.show(nil)
        await self.run(service, from: 10, through: 40)
        XCTAssertEqual(changes.values, [.window(Fixture.window)])
        observation.stop()
    }

    func testARecordedProgramWithoutVideoCostsNothing() async throws {
        for bundle in [Fixture.silent, Fixture.browser] {
            let world = VideoWindowTestWorld(), service = self.service()
            world.show(["Leave"])
            let (observation, changes) = try self.observe(world, service, application: Fixture.selection(bundle, processID: 42))
            XCTAssertNil(service.pollingIntervalNanoseconds, bundle)
            await self.run(service, from: 0, through: 60)
            XCTAssertEqual(world.lookups, 0, bundle)
            XCTAssertEqual(world.requests.count, 0, bundle)
            XCTAssertEqual(changes.values, [])
            observation.stop()
        }
    }

    func testMissingAccessibilityIsReportedOnceAndRecoversQuickly() async throws {
        let world = VideoWindowTestWorld(), service = self.service()
        world.accessibilityTrusted = false
        let (observation, changes) = try self.observe(world, service)
        await self.run(service, from: 0, through: 60)
        XCTAssertEqual(changes.values, [.accessibilityDenied])
        XCTAssertEqual(world.requests.count, 0)
        XCTAssertEqual(world.lookups, 0)
        world.accessibilityTrusted = true
        await self.run(service, from: 62, through: 70)
        XCTAssertEqual(changes.values, [.accessibilityDenied, .waiting])
        XCTAssertEqual(world.requests.count, 1)
        await self.run(service, from: 72, through: 80)
        XCTAssertEqual(world.requests.count, 6)
        observation.stop()
    }

    func testASlowAnswerIsNeitherOverlappedNorDeliveredAfterStop() async throws {
        let world = VideoWindowTestWorld(), service = self.service()
        world.show(["Leave"])
        let asked = self.expectation(description: "first request")
        world.holdAnswers { asked.fulfill() }
        let (first, firstChanges) = try self.observe(world, service)
        service.pollOnce(at: 0)
        await self.fulfillment(of: [asked], timeout: 5)
        let pending = service.videoWindowPoll
        for tick in 1...20 { service.pollOnce(at: Double(tick) * 2) }
        XCTAssertEqual(service.videoWindowPoll, pending, "No second request while the first is open")
        first.stop()
        let (second, secondChanges) = try self.observe(world, service)
        service.pollOnce(at: 42)
        XCTAssertEqual(service.videoWindowPoll, pending, "A new observation waits for the old request")
        XCTAssertEqual(world.requests.count, 1)

        world.releaseAnswers()
        await pending?.value
        XCTAssertEqual(firstChanges.values, [])
        await self.run(service, from: 44, through: 44)
        XCTAssertEqual(world.requests.count, 2)
        XCTAssertEqual(firstChanges.values, [])
        XCTAssertEqual(secondChanges.values, [.window(Fixture.window)])
        second.stop()
    }

    func testStoppingBetweenProgramsAsksNoFurtherOne() async throws {
        let world = VideoWindowTestWorld(), service = self.service()
        world.owners = [Fixture.owner(Fixture.calls, 42), Fixture.owner(Fixture.other, 50)]
        let asked = self.expectation(description: "first program")
        world.holdAnswers { asked.fulfill() }
        let (observation, _) = try self.observe(world, service)
        service.pollOnce(at: 0)
        await self.fulfillment(of: [asked], timeout: 5)
        observation.stop()
        let pending = service.videoWindowPoll
        world.releaseAnswers()
        await pending?.value
        XCTAssertEqual(world.requests.count, 1)
    }

    func testShutdownEndsTheObservationAndClearsItsReader() async throws {
        let world = VideoWindowTestWorld(), service = self.service()
        world.show(["Leave"])
        let asked = self.expectation(description: "request")
        world.holdAnswers { asked.fulfill() }
        let (observation, changes) = try self.observe(world, service)
        service.pollOnce(at: 0)
        await self.fulfillment(of: [asked], timeout: 5)
        let cleared = self.expectation(description: "reader cleared")
        world.onClear = { cleared.fulfill() }
        let shutdown = Task { await service.shutdown() }
        await self.fulfillment(of: [cleared], timeout: 5)
        XCTAssertNotNil(service.videoWindowPoll)
        world.releaseAnswers()
        await shutdown.value
        XCTAssertNil(service.videoWindowPoll)
        XCTAssertNil(service.pollingIntervalNanoseconds)
        await self.run(service, from: 2, through: 40)
        XCTAssertEqual(world.requests.count, 1)
        XCTAssertEqual(world.readerClears, 1)
        XCTAssertEqual(changes.values, [])
        XCTAssertEqual(observation.status, .waiting)
    }

    func testAForgottenObservationStopsThePolling() async throws {
        let world = VideoWindowTestWorld(), service = self.service()
        var observation: MeetingVideoWindowObservation? = try .init(service: service, application: nil, sources: world.sources()) { _ in }
        observation?.start()
        XCTAssertNotNil(service.pollingIntervalNanoseconds)
        observation = nil
        XCTAssertNil(service.pollingIntervalNanoseconds)
        await self.run(service, from: 0, through: 20)
        XCTAssertEqual(world.lookups, 0)
    }

    func testVideoNeitherSlowsNorCrowdsTheMicrophone() async throws {
        let polls = VideoWindowTestMicrophone()
        let service = MeetingCallObservationService(automaticScheduling: false, microphoneFactory: { _, _, _, _ in polls }, keyListenerFactory: { _ in VideoWindowTestKeys() })
        let world = VideoWindowTestWorld()
        let asked = self.expectation(description: "video request")
        world.holdAnswers { asked.fulfill() }
        let microphone = service.makeMicrophoneObservation(application: nil) { _ in }
        try microphone.start()
        let (observation, _) = try self.observe(world, service)
        XCTAssertEqual(service.pollingIntervalNanoseconds, 250_000_000)
        service.pollOnce(at: 0)
        await self.fulfillment(of: [asked], timeout: 5)
        for tick in 1..<40 { service.pollOnce(at: Double(tick) * 0.25) }
        XCTAssertEqual(polls.count, 40)
        XCTAssertEqual(world.requests.count, 1)
        let pending = service.videoWindowPoll
        world.releaseAnswers()
        await pending?.value
        await microphone.stop()
        XCTAssertEqual(service.pollingIntervalNanoseconds, 2_000_000_000)
        observation.stop()

        let reader = MeetingVideoWindowSources().reader as AnyObject
        XCTAssertFalse(reader === MeetingCommunicationAXProbe.shared)
        XCTAssertTrue(reader === MeetingCommunicationAXProbe.callWindow)
    }

    func testAHiddenWindowStillExistsButOnlyForItsProcess() throws {
        let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 40, height: 40), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.orderBack(nil)
        defer { window.close() }
        let number = try XCTUnwrap(UInt32(exactly: window.windowNumber)), process = ProcessInfo.processInfo.processIdentifier
        func exists(_ windowID: UInt32, _ processID: Int32) -> Bool? {
            MeetingVideoWindowSources.windowExists(.init(windowID: windowID, processID: processID, bundleIdentifier: Fixture.calls))
        }
        XCTAssertEqual(exists(number, process), true)
        window.orderOut(nil)
        XCTAssertEqual(exists(number, process), true)
        XCTAssertEqual(exists(number, process + 1), false)
        XCTAssertEqual(exists(4_000_000_000, process), false)
    }

    private func service() -> MeetingCallObservationService { .init(automaticScheduling: false) }

    private func observe(
        _ world: VideoWindowTestWorld,
        _ service: MeetingCallObservationService,
        application: MeetingApplicationIdentity? = nil
    ) throws -> (MeetingVideoWindowObservation, VideoWindowTestChanges) {
        let changes = VideoWindowTestChanges()
        let observation = try MeetingVideoWindowObservation(service: service, application: application, sources: world.sources()) { changes.values.append($0) }
        observation.start()
        return (observation, changes)
    }

    private func run(_ service: MeetingCallObservationService, from start: Double, through end: Double, step: Double = 2) async {
        for uptime in stride(from: start, through: end, by: step) {
            service.pollOnce(at: uptime)
            await service.videoWindowPoll?.value
        }
    }
}

@MainActor
private final class VideoWindowTestChanges {
    var values: [MeetingVideoWindowStatus] = []
}

private final nonisolated class VideoWindowTestMicrophone: MeetingMicrophoneObservationPolling, @unchecked Sendable {
    private let lock = NSLock()
    private var polls = 0
    var count: Int { self.lock.withLock { self.polls } }
    func start() {}
    func requestPoll() { self.lock.withLock { self.polls += 1 } }
    func handleSharedPTT(_ event: MeetingMutePTTListener.Event) {}
    func stop() async {}
}

private final nonisolated class VideoWindowTestKeys: MeetingCallKeyListening {
    func start() -> Bool { false }
    func stop() {}
}

final nonisolated class VideoWindowTestWorld: MeetingCommunicationObservationReading, @unchecked Sendable {
    private struct State {
        var owners = [MeetingVideoWindowFixture.owner(MeetingVideoWindowFixture.calls, 42)]
        var buttons: [Int32: [String]?] = [42: []]
        var windowExists: Bool? = true
        var windowID: UInt32 = 7
        var windowTitle: String?
        var accessibilityTrusted = true
        var requests: [UInt32?] = []
        var windowChecks = 0, lookups = 0, readerClears = 0
        var onRequest: (@Sendable () -> Void)?
        var onClear: (@Sendable () -> Void)?
        var held: [@Sendable () -> Void] = []
    }

    private let lock = NSLock()
    private var state = State()

    var requests: [UInt32?] { self.lock.withLock { self.state.requests } }
    var windowChecks: Int { self.lock.withLock { self.state.windowChecks } }
    var lookups: Int { self.lock.withLock { self.state.lookups } }
    var readerClears: Int { self.lock.withLock { self.state.readerClears } }
    var owners: [MeetingProcessOwner] {
        get { self.lock.withLock { self.state.owners } }
        set { self.lock.withLock { self.state.owners = newValue } }
    }
    var windowExists: Bool? {
        get { self.lock.withLock { self.state.windowExists } }
        set { self.lock.withLock { self.state.windowExists = newValue } }
    }
    var windowID: UInt32 {
        get { self.lock.withLock { self.state.windowID } }
        set { self.lock.withLock { self.state.windowID = newValue } }
    }
    var windowTitle: String? {
        get { self.lock.withLock { self.state.windowTitle } }
        set { self.lock.withLock { self.state.windowTitle = newValue } }
    }
    var accessibilityTrusted: Bool {
        get { self.lock.withLock { self.state.accessibilityTrusted } }
        set { self.lock.withLock { self.state.accessibilityTrusted = newValue } }
    }
    var onClear: (@Sendable () -> Void)? {
        get { self.lock.withLock { self.state.onClear } }
        set { self.lock.withLock { self.state.onClear = newValue } }
    }

    func show(_ buttons: [String]?, processID: Int32 = 42) {
        _ = self.lock.withLock { self.state.buttons.updateValue(buttons, forKey: processID) }
    }

    func holdAnswers(onRequest: @escaping @Sendable () -> Void) { self.lock.withLock { self.state.onRequest = onRequest } }

    func releaseAnswers() {
        let held = self.lock.withLock { () -> [@Sendable () -> Void] in
            defer { self.state.held = []; self.state.onRequest = nil }
            return self.state.held
        }
        held.forEach { $0() }
    }

    func sources() throws -> MeetingVideoWindowSources {
        try .init(
            modules: MeetingVideoWindowFixture.modules(),
            reader: self,
            clearReader: {
                let onClear = self.lock.withLock { () -> (@Sendable () -> Void)? in
                    self.state.readerClears += 1
                    return self.state.onClear
                }
                onClear?()
            },
            runningOwners: { self.lock.withLock { self.state.lookups += 1; return self.state.owners } },
            windowExists: { _ in self.lock.withLock { self.state.windowChecks += 1; return self.state.windowExists } },
            accessibilityTrusted: { self.accessibilityTrusted }
        )
    }

    func request(
        application: MeetingApplicationIdentity,
        boundWindowID: UInt32?,
        boundDocument: String?,
        allowFocusedBrowserWindow: Bool,
        modules: MeetingCommunicationModuleSnapshot,
        completion: @escaping @Sendable ([MeetingCommunicationObservation]?) -> Void
    ) {
        let processID = application.processID ?? 0
        let (labels, onRequest) = self.lock.withLock { () -> ([String]?, (@Sendable () -> Void)?) in
            self.state.requests.append(boundWindowID)
            return (self.state.buttons[processID] ?? nil, self.state.onRequest)
        }
        let windowID = self.windowID, windowTitle = self.windowTitle
        let rows = labels.map { labels -> [MeetingCommunicationObservation] in
            let snapshot = CommunicationObservationSnapshot(
                bundleIdentifier: application.bundleIdentifier,
                processID: processID,
                windowID: windowID,
                windowTitle: windowTitle,
                controls: labels.map { .init(role: "AXButton", labels: [$0]) }
            )
            return modules.resolve(snapshot).map { [.init(snapshot: snapshot, evidence: $0, acquiredAtHostTime: 0)] } ?? []
        }
        guard let onRequest else { completion(rows); return }
        self.lock.withLock { self.state.held.append { completion(rows) } }
        onRequest()
    }

    func ownsFocus(application: MeetingApplicationIdentity, windowID: UInt32, boundDocument: String?, documentVersion: MeetingAXDocumentVersion?) -> Bool { false }
}
