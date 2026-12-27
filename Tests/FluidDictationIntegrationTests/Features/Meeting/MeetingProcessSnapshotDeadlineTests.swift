#if os(macOS)
@testable import FluidVoice_Debug
import Foundation
import os
import XCTest

@MainActor
final class MeetingProcessSnapshotDeadlineTests: XCTestCase {
    private nonisolated static func sample(_ owners: [MeetingProcessOwner]) -> AudioProcessActivitySnapshot {
        .init(processes: [], owners: owners, queryState: .valid)
    }

    private func afterDrain(_ provider: CoreAudioProcessActivityProvider) async throws -> AudioProcessActivitySnapshot {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        var result = await provider.snapshot()
        while result.queryState == .unknown && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
            result = await provider.snapshot()
        }
        return result
    }

    func testStalledOwnersTimeOutWithoutBuildingBacklogAndFreshAttemptRecovers() async throws {
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let release = DispatchSemaphore(value: 0)
        let entered = expectation(description: "Owner lookup started")
        var stages: [String] = []
        let provider = CoreAudioProcessActivityProvider(
            readOwners: {
                let id = reads.withLock { $0 += 1; return $0 }
                if id == 1 {
                    entered.fulfill()
                    XCTAssertEqual(release.wait(timeout: .now() + 3), .success)
                }
                return [.init(processID: Int32(id), bundleIdentifier: "example.app", bundlePath: "/Example.app")]
            },
            readActivity: { owners in
                XCTAssertEqual(owners.first?.processID, 2, "An expired result must not reach HAL")
                return Self.sample(owners)
            },
            timeout: .milliseconds(150),
            timing: { name, ms in
                XCTAssertGreaterThanOrEqual(ms, 0)
                stages.append(name)
            }
        )
        let attempt = Task { await provider.snapshot() }
        await fulfillment(of: [entered], timeout: 1)
        let expired = await attempt.value
        XCTAssertEqual(expired.queryState, .unknown)
        XCTAssertTrue(expired.owners.isEmpty)
        XCTAssertTrue(stages.contains("total.timeout.owners"))
        for _ in 0..<50 {
            let busy = await provider.snapshot()
            XCTAssertEqual(busy.queryState, .unknown)
        }
        XCTAssertEqual(stages.filter { $0 == "total.busy" }.count, 50)
        XCTAssertEqual(reads.withLock { $0 }, 1)
        release.signal()
        let valid = try await self.afterDrain(provider)
        XCTAssertEqual(valid.owners.first?.processID, 2)
        XCTAssertEqual(valid.queryState, .valid)
        XCTAssertEqual(stages.last, "total.valid")
        for stage in ["owners", "hal", "resolve"] {
            for phase in ["queue", "work", "resume"] {
                XCTAssertTrue(stages.contains(stage + "." + phase))
            }
        }
    }

    func testCancellationReturnsBeforeUninterruptibleWorkAndSkipsQueuedRead() async {
        let release = DispatchSemaphore(value: 0)
        let entered = expectation(description: "Native lookup holds the queue")
        let provider = CoreAudioProcessActivityProvider(
            readOwners: {
                entered.fulfill()
                XCTAssertEqual(release.wait(timeout: .now() + 3), .success)
                return []
            },
            readActivity: { _ in XCTFail("Cancelled read continued"); return Self.sample([]) },
            timeout: .seconds(5)
        )
        let caller = Task { await provider.snapshot() }
        await fulfillment(of: [entered], timeout: 1)
        caller.cancel()
        let cancelled = await caller.value
        XCTAssertEqual(cancelled.queryState, .unknown)
        let drained = expectation(description: "The expired queue entry drained")
        let waiting = CoreAudioProcessActivityProvider(
            readOwners: { XCTFail("Expired queued read started"); return [] },
            timeout: .milliseconds(50),
            timing: { phase, _ in if phase == "owners.resume" { drained.fulfill() } }
        )
        let timedOut = await waiting.snapshot()
        XCTAssertEqual(timedOut.queryState, .unknown)
        release.signal()
        await fulfillment(of: [drained], timeout: 1)
    }

    func testAStalledResolutionCannotPublishLateInput() async throws {
        let release = DispatchSemaphore(value: 0)
        let once = OSAllocatedUnfairLock(initialState: true)
        var totals: [String] = []
        let provider = CoreAudioProcessActivityProvider(
            readOwners: { [] },
            readActivity: { Self.sample($0) },
            resolveOwners: { sample in
                var resolved = sample
                if once.withLock({ value in defer { value = false }; return value }) {
                    XCTAssertEqual(release.wait(timeout: .now() + 3), .success)
                    resolved.ownerActivity = [1: true]
                } else {
                    resolved.ownerActivity = [:]
                }
                return resolved
            },
            timeout: .milliseconds(150),
            timing: { stage, _ in if stage.hasPrefix("total.") { totals.append(stage) } }
        )
        let expired = await provider.snapshot()
        XCTAssertEqual(expired.queryState, .unknown)
        XCTAssertNil(expired.ownerActivity)
        XCTAssertEqual(totals, ["total.timeout.resolve"])
        release.signal()
        let fresh = try await self.afterDrain(provider)
        XCTAssertEqual(fresh.ownerActivity, [:])
        XCTAssertEqual(totals.filter { $0 == "total.valid" }.count, 1)
    }

    func testUnknownHALResponseSkipsPathResolution() async {
        var terminal = ""
        let provider = CoreAudioProcessActivityProvider(
            readOwners: { [] },
            readActivity: { _ in .init(processes: [], owners: [], queryState: .unknown) },
            resolveOwners: { XCTFail("Invalid sample was resolved"); return $0 },
            timing: { stage, _ in terminal = stage }
        )
        let sample = await provider.snapshot()
        XCTAssertEqual(sample.queryState, .unknown)
        XCTAssertEqual(terminal, "total.unknown")
    }
}
#endif
