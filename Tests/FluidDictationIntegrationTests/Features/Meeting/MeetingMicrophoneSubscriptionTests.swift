#if os(macOS)
import CoreAudio
@testable import FluidVoice_Debug
import Foundation
import XCTest

@MainActor
final class MeetingMicrophoneSubscriptionTests: XCTestCase {
    private enum Key: Hashable {
        case restart, devices, input(AudioObjectID)

        init(_ id: AudioObjectID, _ address: AudioObjectPropertyAddress) {
            switch address.mSelector {
            case kAudioHardwarePropertyServiceRestarted: self = .restart
            case kAudioHardwarePropertyDevices: self = .devices
            default: self = .input(id)
            }
        }
    }

    @MainActor
    private final class Hardware {
        var inputs: [AudioObjectID] = [10, 11]
        var listeners: [Key: AudioObjectPropertyListenerBlock] = [:]
        var addFailures: [Key: Int] = [:]
        var removeFailures: [Key: OSStatus] = [:]
        var adds: [Key: Int] = [:]
        var consecutiveFailures: [Key: Int] = [:]
        var removes: [Key: Int] = [:]
        var waits: [Int] = []
        var unreadable = Set<AudioObjectID>()
        var reads: [AudioObjectID: Int] = [:]
        var active = Set<AudioObjectID>()
        var onAdd: ((Key) -> Void)?
        var beforeWait: (() -> Void)?
        var work: CoreAudioMicActivitySignal.Hardware {
            .init(add: { id, address, listener in
                let key = Key(id, address)
                self.adds[key, default: 0] += 1
                if self.addFailures[key, default: 0] > 0 {
                    self.addFailures[key, default: 0] -= 1
                    return kAudioHardwareUnspecifiedError
                }
                XCTAssertNil(self.listeners[key], "Duplicate subscription")
                self.listeners[key] = listener
                self.onAdd?(key)
                return noErr
            }, remove: { id, address, _ in
                let key = Key(id, address)
                self.removes[key, default: 0] += 1
                if self.consecutiveFailures[key, default: 0] > 0 {
                    self.consecutiveFailures[key, default: 0] -= 1
                    return kAudioHardwareUnspecifiedError
                }
                if let status = self.removeFailures.removeValue(forKey: key) {
                    if status == kAudioHardwareBadObjectError { self.listeners[key] = nil }
                    return status
                }
                self.listeners[key] = nil
                return noErr
            }, devices: {
                self.inputs.map { .init(id: $0, uid: "input-\($0)", name: "Test", hasInput: true, hasOutput: false) }
            }, running: { id in
                self.reads[id, default: 0] += 1
                return self.unreadable.contains(id) ? nil : self.active.contains(id)
            }, wait: { milliseconds in
                self.waits.append(milliseconds)
                self.beforeWait?()
                try await Task.sleep(for: .milliseconds(3))
            })
        }

        func fire(_ key: Key) throws {
            var address = AudioObjectPropertyAddress()
            try XCTUnwrap(self.listeners[key])(0, &address)
        }
    }

    private func until(_ condition: () -> Bool, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition(), line: line)
    }

    func testCatalogFailureKeepsRestartListenerAndBacksOff() async throws {
        let hal = Hardware()
        hal.addFailures = [.devices: 10]
        let signal = CoreAudioMicActivitySignal(hardware: hal.work)
        signal.start()
        defer { signal.stop() }
        try await self.until { hal.listeners.count == 4 }
        XCTAssertEqual(hal.adds[.restart], 1)
        XCTAssertEqual(hal.adds[.devices], 11)
        XCTAssertEqual(hal.waits, [250, 250, 250, 500, 1_000, 2_000, 4_000, 8_000, 8_000, 8_000])
        XCTAssertTrue(hal.removes.isEmpty)
    }

    func testMissingMicrophoneRecoversWithoutDisturbingAnotherOrInventingAnEdge() async throws {
        let hal = Hardware()
        hal.addFailures = [.input(10): 2]
        hal.active.insert(10)
        let signal = CoreAudioMicActivitySignal(hardware: hal.work)
        var edges: [Bool] = []
        signal.onEdge = { edges.append($0.isActive) }
        signal.start()
        defer { signal.stop() }
        try await self.until { hal.listeners.count == 4 }
        XCTAssertEqual(hal.adds[.input(10)], 3)
        XCTAssertEqual(hal.adds[.input(11)], 1)
        XCTAssertEqual(hal.reads[11], 2)
        XCTAssertTrue(hal.removes.isEmpty)
        XCTAssertEqual(edges, [])
        hal.active.remove(10)
        try hal.fire(.input(10))
        try await self.until { edges == [false] }
    }

    func testRemovalRetriesTransientErrorsButNotDisconnectedDevices() async throws {
        let hal = Hardware()
        hal.removeFailures = [.input(11): kAudioHardwareBadObjectError, .input(10): kAudioHardwareUnspecifiedError]
        let signal = CoreAudioMicActivitySignal(hardware: hal.work)
        signal.start()
        try await self.until { hal.listeners.count == 4 }
        signal.stop()
        try await self.until { hal.removes.count == 4 }
        XCTAssertEqual(hal.removes[.input(10)], 2)
        XCTAssertEqual(hal.removes[.input(11)], 1)
        XCTAssertTrue(hal.listeners.isEmpty)
    }

    func testStoppingDuringEachRegistrationRetiresItsLateSuccess() async throws {
        for last in [Key.restart, .devices, .input(10)] {
            let hal = Hardware()
            let signal = CoreAudioMicActivitySignal(hardware: hal.work)
            hal.onAdd = { [weak signal] key in
                if key == last { signal?.stop() }
            }
            signal.start()
            try await self.until { hal.removes[last] == 1 && hal.listeners.isEmpty }
            XCTAssertNil(hal.adds[.input(11)])
            XCTAssertEqual(hal.adds, hal.removes)
            XCTAssertTrue(hal.waits.isEmpty)
        }
    }

    func testServiceRestartDuringDeviceRetryDropsStaleRegistrations() async throws {
        let hal = Hardware()
        hal.addFailures = [.input(10): 1]
        var work = hal.work
        work.wait = { _ in
            let restart = try XCTUnwrap(hal.listeners[.restart])
            hal.listeners.removeAll()
            var address = AudioObjectPropertyAddress()
            restart(0, &address)
            try await Task.sleep(for: .seconds(5))
        }
        let signal = CoreAudioMicActivitySignal(hardware: work)
        signal.start()
        defer { signal.stop() }
        try await self.until { hal.listeners.count == 4 }
        XCTAssertEqual(hal.adds[.restart], 2)
        XCTAssertTrue(hal.removes.isEmpty)
    }

    func testDisconnectAndReconnectBeforeRetryDiscardsLateActivity() async throws {
        let hal = Hardware()
        hal.addFailures = [.input(11): 1]
        var work = hal.work
        var late: AudioObjectPropertyListenerBlock?
        work.wait = { _ in
            late = hal.listeners[.input(10)]
            try hal.fire(.devices)
            try await Task.sleep(for: .seconds(5))
        }
        let signal = CoreAudioMicActivitySignal(hardware: work)
        var edges: [Bool] = []
        signal.onEdge = { edges.append($0.isActive) }
        signal.start()
        defer { signal.stop() }
        try await self.until { hal.listeners.count == 4 }
        XCTAssertEqual(hal.removes, [.input(10): 1])
        XCTAssertEqual(hal.adds[.input(10)], 2)
        hal.active.insert(10)
        var address = AudioObjectPropertyAddress()
        try XCTUnwrap(late)(0, &address)
        hal.active.insert(11)
        try hal.fire(.input(11))
        try await self.until { hal.reads[11] == 4 }
        XCTAssertEqual(hal.reads[10], 4)
        XCTAssertEqual(edges, [true])
    }

    func testRegistrationRechecksAnEdgeButFailedQueriesAreNotARelease() async throws {
        let hal = Hardware()
        hal.inputs = [10, 10]
        hal.onAdd = { [weak hal] key in
            if key == .input(10) { hal?.active.insert(10) }
        }
        let signal = CoreAudioMicActivitySignal(hardware: hal.work)
        var edges: [Bool] = []
        signal.onEdge = { edges.append($0.isActive) }
        signal.start()
        defer { signal.stop() }
        try await self.until { edges == [true] }
        XCTAssertEqual(hal.adds[.input(10)], 1)
        hal.unreadable.insert(10)
        try hal.fire(.input(10))
        try await self.until { hal.reads[10, default: 0] >= 3 }
        XCTAssertEqual(edges, [true])
        hal.unreadable = []
        hal.active = []
        try hal.fire(.input(10))
        try await self.until { edges == [true, false] }
    }

    func testAnUnknownBaselineDoesNotInventTheStartOfACall() async throws {
        let hal = Hardware()
        hal.unreadable.insert(10)
        hal.active.insert(10)
        hal.onAdd = { [weak hal] key in
            if key == .input(10) { hal?.unreadable.remove(10) }
        }
        let signal = CoreAudioMicActivitySignal(hardware: hal.work)
        var edges: [Bool] = []
        signal.onEdge = { edges.append($0.isActive) }
        signal.start()
        defer { signal.stop() }
        try await self.until { hal.reads[11] == 2 }
        XCTAssertTrue(edges.isEmpty)
        hal.active = []
        try hal.fire(.input(10))
        try await self.until { edges == [false] }
    }

    func testStopCancelsPendingRetryAndRestartGetsTheFastDelay() async throws {
        let hal = Hardware()
        hal.addFailures = [.restart: 5]
        let signal = CoreAudioMicActivitySignal(hardware: hal.work)
        hal.beforeWait = { [weak signal, weak hal] in
            if hal?.waits.count == 4 { signal?.stop() }
        }
        signal.start()
        try await self.until { hal.waits.count == 4 }
        signal.start()
        defer { signal.stop() }
        try await self.until { hal.listeners.count == 4 }
        XCTAssertEqual(hal.adds[.restart], 6)
        XCTAssertEqual(hal.waits, [250, 250, 250, 500, 250])
    }

    func testReleaseRecoversAfterOneBadReadWithoutNeedingAnotherNotification() async throws {
        let hal = Hardware()
        hal.active.insert(10)
        hal.beforeWait = { [weak hal] in hal?.unreadable = [] }
        let signal = CoreAudioMicActivitySignal(hardware: hal.work)
        var edges: [Bool] = []
        signal.onEdge = { edges.append($0.isActive) }
        signal.start()
        defer { signal.stop() }
        try await self.until { hal.reads[11] == 2 }
        hal.active = []
        hal.unreadable.insert(10)
        try hal.fire(.input(10))
        try await self.until { edges == [false] }
        hal.active.insert(10)
        try hal.fire(.input(10))
        try await self.until { edges == [false, true] }
        XCTAssertEqual(hal.reads[10], 5)
        XCTAssertEqual(hal.adds[.input(10)], 1)
        XCTAssertEqual(hal.reads[11], 2)
        XCTAssertTrue(hal.removes.isEmpty)
    }

    func testAnOldDeviceCannotPublishDuringEnumerationOfAReusedID() async throws {
        let hal = Hardware()
        var work = hal.work
        let enumerate = work.devices
        var resume: CheckedContinuation<Void, Never>?
        work.devices = {
            if hal.reads[11] != nil { await withCheckedContinuation { resume = $0 } }
            return await enumerate()
        }
        let signal = CoreAudioMicActivitySignal(hardware: work)
        var edges: [Bool] = []
        signal.onEdge = { edges.append($0.isActive) }
        signal.start()
        defer { signal.stop(); resume?.resume() }
        try await self.until { hal.reads[11] == 2 }
        let late = try XCTUnwrap(hal.listeners[.input(10)])
        try hal.fire(.devices)
        try await self.until { resume != nil }
        hal.active.insert(10)
        var address = AudioObjectPropertyAddress()
        late(0, &address)
        // Join callback delivery before allowing the new device list to return.
        await withCheckedContinuation { continuation in
            MeetingMicrophoneEventExecution.afterHALCallback {
                Task { @MainActor in continuation.resume() }
            }
        }
        XCTAssertEqual(hal.reads[10], 2)
        XCTAssertTrue(edges.isEmpty)
        resume?.resume()
        resume = nil
        try await self.until { hal.reads[11] == 4 }
        XCTAssertEqual(hal.adds[.input(10)], 2)
        XCTAssertTrue(edges.isEmpty)
    }

    func testUnavailableHardwareDoesNotWakeForeverOrReadTheOtherDevice() async throws {
        let hal = Hardware()
        let signal = CoreAudioMicActivitySignal(hardware: hal.work)
        var edges: [Bool] = []
        signal.onEdge = { edges.append($0.isActive) }
        signal.start()
        defer { signal.stop() }
        try await self.until { hal.reads[11] == 2 }
        hal.unreadable.insert(10)
        try hal.fire(.input(10))
        try await self.until { hal.reads[10, default: 0] >= 6 }
        XCTAssertEqual(hal.waits, [80, 160, 240])
        XCTAssertEqual(hal.reads[11], 2)
        XCTAssertTrue(edges.isEmpty)
        hal.unreadable = []
        hal.active.insert(10)
        try hal.fire(.input(10))
        try await self.until { edges == [true] }
    }

    func testDeviceListChangePreservesAnUnconfirmedReleaseButNotAnUnobservedStart() async throws {
        let hal = Hardware()
        hal.active.insert(10)
        var work = hal.work
        work.wait = { _ in
            hal.waits.append(1)
            try await Task.sleep(for: .seconds(5))
        }
        let signal = CoreAudioMicActivitySignal(hardware: work)
        var edges: [Bool] = []
        signal.onEdge = { edges.append($0.isActive) }
        signal.start()
        defer { signal.stop() }
        try await self.until { hal.reads[11] == 2 }
        hal.active = []
        hal.unreadable.insert(10)
        try hal.fire(.input(10))
        try await self.until { hal.waits == [1] }
        hal.unreadable = []
        hal.inputs.append(12)
        hal.active = [11, 12]
        try hal.fire(.devices)
        try await self.until { hal.reads[12] == 2 }
        XCTAssertEqual(edges, [false])
        hal.active.insert(10)
        try hal.fire(.input(10))
        try await self.until { hal.reads[10, default: 0] >= 6 }
        XCTAssertEqual(edges, [false, true])
    }

    func testRepeatedRemovalFailuresCannotLeaveAnOrphanAfterStop() async throws {
        let hal = Hardware()
        hal.consecutiveFailures = [.devices: 2, .input(10): 3]
        let signal = CoreAudioMicActivitySignal(hardware: hal.work)
        signal.start()
        try await self.until { hal.reads[11] == 2 }
        signal.stop()
        try await self.until { hal.listeners.isEmpty }
        XCTAssertEqual(hal.removes[.devices], 3)
        XCTAssertEqual(hal.removes[.input(10)], 4)
        XCTAssertEqual(hal.adds.values.reduce(0, +), 4)
    }

    func testUnresolvedListenerIsRetiredBeforeAnImmediateRestart() async throws {
        let hal = Hardware()
        hal.consecutiveFailures = [.input(10): 9, .restart: 2]
        let signal = CoreAudioMicActivitySignal(hardware: hal.work)
        var edges: [Bool] = []
        signal.onEdge = { edges.append($0.isActive) }
        signal.start()
        defer { signal.stop() }
        try await self.until { hal.reads[11] == 2 }
        let late = try XCTUnwrap(hal.listeners[.input(10)])
        signal.stop()
        signal.start()
        try await self.until { hal.adds[.input(10)] == 2 && hal.listeners.count == 4 }
        XCTAssertEqual(hal.removes[.input(10)], 10)
        XCTAssertEqual(hal.adds[.input(11)], 2)
        let reads = hal.reads[10]
        hal.active.insert(10)
        var address = AudioObjectPropertyAddress()
        late(0, &address)
        hal.active.insert(11)
        try hal.fire(.input(11))
        try await self.until { edges == [true] }
        XCTAssertEqual(hal.reads[10], reads)
    }
}
#endif
