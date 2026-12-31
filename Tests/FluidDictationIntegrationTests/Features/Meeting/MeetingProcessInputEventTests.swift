#if os(macOS)
import CoreAudio
import ApplicationServices
@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Exercise the real registration and notification path with no permission, device or microphone.
@MainActor
final class MeetingProcessInputEventTests: XCTestCase {
    private nonisolated struct Key: Hashable {
        let object: AudioObjectID
        let selector: AudioObjectPropertySelector
        let scope: AudioObjectPropertyScope

        init(_ object: AudioObjectID, _ address: AudioObjectPropertyAddress) {
            self.object = object
            self.selector = address.mSelector
            self.scope = address.mScope
        }

        init(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) {
            self.object = object
            self.selector = selector
            self.scope = scope
        }
    }

    private nonisolated final class HAL: MeetingProcessEventHAL, @unchecked Sendable {
        struct State {
            // swiftlint:disable:next discouraged_optional_collection
            var processes: [AudioObjectID]? = [10]
            var active: Set<AudioObjectID> = []
            var unavailable: Set<AudioObjectID> = []
            var listeners: [Key: AudioObjectPropertyListenerBlock] = [:]
            var adds = 0
            var removals = 0
            var reads = 0
            var rejectAdd: Key?
            var failRemovalOnce = false
            var onMainThread = false
            var holdFirstProcess = false
            var didHold = false
        }

        let resumeInstallation = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var storage = State()
        var state: State { self.lock.withLock { self.storage } }

        func change(_ body: (inout State) -> Void) {
            self.lock.withLock { body(&self.storage) }
        }

        // swiftlint:disable:next discouraged_optional_collection
        func processes() -> [AudioObjectID]? {
            self.change {
                $0.reads += 1
                $0.onMainThread = $0.onMainThread || Thread.isMainThread
            }
            return self.state.processes
        }

        func bundle(_ id: AudioObjectID) -> String? { "test.\(id)" }

        func active(_ id: AudioObjectID, output: Bool) -> Bool? {
            let hold = self.lock.withLock {
                guard self.storage.holdFirstProcess, !self.storage.didHold else { return false }
                self.storage.didHold = true
                return true
            }
            if hold { _ = self.resumeInstallation.wait(timeout: .now() + 2) }
            let state = self.state
            if state.unavailable.contains(id) { return nil }
            return state.active.contains(id) || output
        }

        func add(_ id: AudioObjectID, _ address: AudioObjectPropertyAddress, _ listener: @escaping AudioObjectPropertyListenerBlock) -> OSStatus {
            self.lock.withLock {
                let key = Key(id, address)
                if self.storage.rejectAdd == key { return kAudioHardwareUnspecifiedError }
                self.storage.adds += 1
                self.storage.onMainThread = self.storage.onMainThread || Thread.isMainThread
                self.storage.listeners[key] = listener
                return noErr
            }
        }

        func remove(_ id: AudioObjectID, _ address: AudioObjectPropertyAddress, _ listener: @escaping AudioObjectPropertyListenerBlock) -> OSStatus {
            self.lock.withLock {
                if self.storage.failRemovalOnce {
                    self.storage.failRemovalOnce = false
                    return kAudioHardwareUnspecifiedError
                }
                self.storage.removals += 1
                self.storage.onMainThread = self.storage.onMainThread || Thread.isMainThread
                self.storage.listeners[Key(id, address)] = nil
                return noErr
            }
        }

        func fire(_ key: Key) throws {
            let listener = try XCTUnwrap(self.state.listeners[key])
            var address = AudioObjectPropertyAddress(mSelector: key.selector, mScope: key.scope, mElement: kAudioObjectPropertyElementMain)
            listener(1, &address)
        }
    }

    private let list = Key(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList)
    private let restart = Key(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyServiceRestarted)
    private let input = Key(10, kAudioProcessPropertyDevices, kAudioObjectPropertyScopeInput)
    private let running = Key(10, kAudioProcessPropertyIsRunningInput)

    func testPendingJoinHandlesBrowsersThatOnlyPublishMainWindowOrCreationEvents() {
        var subscribed = Set<String>()
        XCTAssertTrue(MeetingPendingJoinFocus.subscribe { name in
            subscribed.insert(name)
            return name == kAXFocusedWindowChangedNotification as String
        })
        XCTAssertTrue(subscribed.contains(kAXWindowCreatedNotification as String))
        XCTAssertTrue(subscribed.contains(kAXMainWindowChangedNotification as String))
        XCTAssertTrue(MeetingPendingJoinFocus.subscribe { $0 == kAXWindowCreatedNotification as String })
        XCTAssertFalse(MeetingPendingJoinFocus.subscribe { _ in false })
    }

    func testACallPageNeedsEveryNotificationOfItsBrowser() {
        let names = MeetingPendingJoinFocus.pageWindowNotifications
        for name in [kAXTitleChangedNotification, kAXWindowMovedNotification, kAXWindowResizedNotification] {
            XCTAssertTrue(names.contains(name as String))
        }
        XCTAssertFalse(MeetingPendingJoinFocus.pageNotifications.contains(kAXTitleChangedNotification as String), "Any tab renames something")
        var asked: [String] = []
        XCTAssertTrue(MeetingPendingJoinFocus.subscribe(to: names, needsAll: true) { asked.append($0); return true })
        XCTAssertEqual(asked, names)
        for missing in names { XCTAssertFalse(MeetingPendingJoinFocus.subscribe(to: names, needsAll: true) { $0 != missing }) }
    }

    func testARefusedSubscriptionIsReportedOnceAfterItsRetry() async {
        let answered = expectation(description: "The outcome")
        let focus = MeetingPendingJoinFocus { _ in nil }
        defer { focus.stop() }
        focus.observe(
            processID: Int32.max,
            installed: { isInstalled in
                XCTAssertFalse(isInstalled)
                answered.fulfill()
            },
            changed: { _ in XCTFail("Nothing is watched") }
        )
        await fulfillment(of: [answered], timeout: 2)
        var own: [Bool] = []
        focus.observe(processID: ProcessInfo.processInfo.processIdentifier, installed: { own.append($0) }, changed: { _ in XCTFail("Nothing is watched") })
        XCTAssertEqual(own, [false])
    }

    func testJoinFocusRetriesOnceOffMainWhenAXIsUnavailable() async throws {
        let attempts = expectation(description: "One initial registration and one retry")
        attempts.expectedFulfillmentCount = 2
        let focus = MeetingPendingJoinFocus { pid in
            XCTAssertFalse(Thread.isMainThread)
            XCTAssertEqual(pid, Int32.max)
            attempts.fulfill()
            return nil
        }
        defer { focus.stop() }
        focus.observe(processID: Int32.max) { XCTFail("Unavailable AX cannot signal a meeting") }
        await fulfillment(of: [attempts], timeout: 2)
    }

    func testJoinFocusDoesNotRetryRetiredOwnerOrSubscribeToSelf() async {
        let invalid = expectation(description: "No stale registration")
        invalid.isInverted = true
        let first = expectation(description: "Initial attempt")
        first.assertForOverFulfill = true
        let focus = MeetingPendingJoinFocus { pid in
            if pid == Int32.max {
                first.fulfill()
            } else {
                invalid.fulfill()
            }
            return nil
        }
        focus.observe(processID: ProcessInfo.processInfo.processIdentifier) { XCTFail() }
        focus.observe(processID: Int32.max) { XCTFail() }
        await fulfillment(of: [first], timeout: 1)
        focus.stop()
        await fulfillment(of: [invalid], timeout: 0.5)
    }

    private func waitFor(_ check: () -> Bool, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !check() {
            if ContinuousClock.now >= deadline {
                XCTFail("Timed out waiting for listener state", line: line)
                return
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func testHotInputDeviceNotificationsWithoutRunningEdgeCoalesceAndDoNoIdleWork() async throws {
        let hal = HAL()
        let events = MeetingProcessInputEvents(hal: hal)
        var count = 0
        events.start { count += 1 }
        defer { events.stop() }
        events.start { XCTFail("Duplicate start replaced the handler") }
        try await self.waitFor { hal.state.listeners.count == 4 }
        XCTAssertEqual(Set(hal.state.listeners.keys), [self.list, self.restart, self.input, self.running])
        XCTAssertEqual(count, 0)
        hal.change { $0.active = [10] }
        for _ in 0..<100 { try hal.fire(self.input) }
        try await self.waitFor { count > 0 }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(count, 1)
        XCTAssertEqual(hal.state.reads, 1)
        hal.change { $0.active = [] }
        try hal.fire(self.running)
        try await self.waitFor { count == 2 }
        events.stop()
        events.stop()
        try await self.waitFor { hal.state.listeners.isEmpty }
        XCTAssertEqual(hal.state.removals, hal.state.adds)
        XCTAssertFalse(hal.state.onMainThread)
    }

    func testFilteredOutputAndAlreadyRunningInputAtRegistration() async throws {
        let hal = HAL()
        hal.change { $0.processes = [10, 11] }
        let events = MeetingProcessInputEvents(observeOutput: { $0 == "test.11" }, hal: hal)
        var count = 0
        events.start { count += 1 }
        defer { events.stop() }
        try await self.waitFor { count == 1 }
        let output = Key(11, kAudioProcessPropertyDevices, kAudioObjectPropertyScopeOutput)
        XCTAssertNil(hal.state.listeners[Key(10, kAudioProcessPropertyDevices, kAudioObjectPropertyScopeOutput)])
        try hal.fire(output)
        try await self.waitFor { count == 2 }
        hal.change { $0.active = [12]; $0.processes = [10, 11, 12] }
        try hal.fire(self.list)
        try await self.waitFor { count == 3 }
        hal.change { $0.processes = [10, 11] }
        try hal.fire(self.list)
        try await self.waitFor { count == 4 }
    }

    func testInactiveChurnAndRetiredProcessCallbacksDoNotInvalidate() async throws {
        let hal = HAL()
        let events = MeetingProcessInputEvents(hal: hal)
        var count = 0
        events.start { count += 1 }
        defer { events.stop() }
        try await self.waitFor { hal.state.listeners.count == 4 }
        let stale = try XCTUnwrap(hal.state.listeners[self.input])
        hal.change { $0.processes = [13] }
        try hal.fire(self.list)
        try await self.waitFor { hal.state.removals == 2 }
        hal.change { $0.processes = [10] }
        try hal.fire(self.list)
        try await self.waitFor { hal.state.listeners[self.input] != nil }
        var address = AudioObjectPropertyAddress()
        stale(0, &address)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(count, 0)
        try hal.fire(self.input)
        try await self.waitFor { count == 1 }
    }

    func testUnknownCatalogPreservesListenersAndFailedAddRecovers() async throws {
        let hal = HAL()
        hal.change { $0.rejectAdd = self.input }
        let events = MeetingProcessInputEvents(hal: hal)
        var count = 0
        events.start { count += 1 }
        defer { events.stop() }
        try await self.waitFor { hal.state.listeners.count == 3 }
        hal.change { $0.rejectAdd = nil; $0.active = [10] }
        try await self.waitFor { hal.state.listeners.count == 4 && count == 1 }
        hal.change { $0.processes = nil }
        try hal.fire(self.list)
        try await self.waitFor { hal.state.reads >= 3 }
        XCTAssertEqual(hal.state.listeners.count, 4)
        XCTAssertEqual(hal.state.removals, 0)
        hal.change { $0.processes = [10] }
        try hal.fire(self.restart)
        try await self.waitFor { count == 2 && hal.state.adds == 8 }
        hal.change { $0.failRemovalOnce = true }
        events.stop()
        try await self.waitFor { hal.state.listeners.isEmpty }
        XCTAssertEqual(hal.state.removals, 8)
    }

    func testStoppingMidInstallReleasesTheFirstBatchWithoutSubscribingTheWholeCatalog() async throws {
        let hal = HAL()
        hal.change {
            $0.holdFirstProcess = true
            $0.processes = Array(10..<110)
            $0.active = Set(10..<110)
        }
        let events = MeetingProcessInputEvents(hal: hal)
        defer { events.stop(); hal.resumeInstallation.signal() }
        events.start { XCTFail("An interrupted setup cannot signal a call") }
        try await self.waitFor { hal.state.didHold }
        events.stop()
        hal.resumeInstallation.signal()
        try await self.waitFor { hal.state.listeners.isEmpty }
        XCTAssertGreaterThan(hal.state.adds, 2)
        XCTAssertLessThan(hal.state.adds, 202)
        XCTAssertEqual(hal.state.removals, hal.state.adds)
    }

    func testLargeCatalogInstallsEveryBatchButNotDuplicateOrInvalidObjects() async throws {
        let hal = HAL()
        hal.change { $0.processes = [0, 1, 10] + Array(10..<74) }
        let events = MeetingProcessInputEvents(hal: hal)
        defer { events.stop() }
        events.start { XCTFail("Inactive processes never prompt") }
        try await self.waitFor { hal.state.listeners.count == 130 }
        XCTAssertEqual(hal.state.adds, 130)
        events.stop()
        try await self.waitFor { hal.state.listeners.isEmpty }
        XCTAssertEqual(hal.state.removals, hal.state.adds)
    }

    func testRestartRetiresNotificationsAndUnknownInitialActivityRecovers() async throws {
        let hal = HAL()
        let events = MeetingProcessInputEvents(hal: hal)
        events.start { XCTFail("Stopped handler was invoked") }
        try await self.waitFor { hal.state.listeners.count == 4 }
        let late = try XCTUnwrap(hal.state.listeners[self.input])
        try hal.fire(self.input)
        events.stop()
        var count = 0
        hal.change { $0.unavailable = [10] }
        events.start { count += 1 }
        defer { events.stop() }
        try await self.waitFor { hal.state.adds == 8 }
        var address = AudioObjectPropertyAddress()
        late(0, &address)
        hal.change { $0.unavailable = []; $0.active = [10] }
        try await self.waitFor { count == 1 }
        events.stop()
        try await self.waitFor { hal.state.listeners.isEmpty }
        XCTAssertEqual(hal.state.adds, hal.state.removals)
    }
}
#endif
