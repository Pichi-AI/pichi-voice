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
        var removes: [Key: Int] = [:]
        var waits: [Int] = []
        var reads: [AudioObjectID: Int] = [:]
        var active = Set<AudioObjectID>()
        var onAdd: ((Key) -> Void)?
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
                return self.active.contains(id)
            }, wait: { milliseconds in
                self.waits.append(milliseconds)
                try await Task.sleep(for: .milliseconds(3))
            })
        }

        func fire(_ key: Key) throws {
            var address = AudioObjectPropertyAddress()
            try XCTUnwrap(self.listeners[key])(0, &address)
        }
    }

    private func until(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition())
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
}
#endif
