#if os(macOS)
import CoreAudio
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

    func testOnlyLatestRetryWakesWhenStalledOwnerActuallyFinishes() async throws {
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let entered = expectation(description: "Owner read started")
        let drained = expectation(description: "Latest caller may request a fresh measurement")
        var reports: [String] = []
        let provider = CoreAudioProcessActivityProvider(
            readOwners: {
                let n = reads.withLock { $0 += 1; return $0 }
                if n == 1 {
                    entered.fulfill()
                    XCTAssertEqual(release.wait(timeout: .now() + 4), .success)
                }
                return [.init(processID: Int32(n), bundleIdentifier: "private.identifier", bundlePath: "/Private.app")]
            },
            readActivity: { Self.sample($0) },
            timeout: .milliseconds(150),
            reportDelay: { reports.append($0) }
        )
        let first = Task { await provider.snapshot() }
        await fulfillment(of: [entered], timeout: 1)
        let expired = await first.value
        XCTAssertEqual(expired.queryState, .unknown)
        for _ in 0..<50 {
            provider.retryWhenAvailable { XCTFail("A superseded caller woke up") }
            let busy = await provider.snapshot()
            XCTAssertEqual(busy.queryState, .unknown)
        }
        var wakes = 0
        provider.retryWhenAvailable { wakes += 1; drained.fulfill() }
        XCTAssertEqual(wakes, 0)
        XCTAssertEqual(reads.withLock { $0 }, 1)
        release.signal()
        await fulfillment(of: [drained], timeout: 2)
        let fresh = await provider.snapshot()
        XCTAssertEqual(fresh.owners.first?.processID, 2)
        XCTAssertEqual(wakes, 1)
        XCTAssertEqual(reports.count, 1)
        let line = try XCTUnwrap(reports.first)
        XCTAssertTrue(line.contains("stage=owners"))
        XCTAssertTrue(line.contains("busy=50"))
        XCTAssertFalse(line.lowercased().contains("private"))
        XCTAssertFalse(line.contains("/"))
        provider.retryWhenAvailable { wakes += 1 }
        XCTAssertEqual(wakes, 2, "No outstanding work means no extra delay")
    }

    func testStoppedCallerCanRemoveRecoveryBeforeDrain() async throws {
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let once = OSAllocatedUnfairLock(initialState: true)
        let provider = CoreAudioProcessActivityProvider(
            readOwners: { [] },
            readActivity: { Self.sample($0) },
            resolveOwners: { value in
                if once.withLock({ flag in defer { flag = false }; return flag }) {
                    XCTAssertEqual(release.wait(timeout: .now() + 3), .success)
                }
                return value
            },
            timeout: .milliseconds(150)
        )
        let blocked = await provider.snapshot()
        XCTAssertEqual(blocked.queryState, .unknown)
        provider.retryWhenAvailable { XCTFail("A retired read cannot wake its former detector") }
        provider.retryWhenAvailable(nil)
        release.signal()
        let fresh = try await self.afterDrain(provider)
        XCTAssertEqual(fresh.queryState, .valid)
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

    func testLiveHelperPrefilterSkipsUnrelatedMetadataAndStillRejectsDuplicateOwners() {
        let root = "/Applications/Unknown.app"
        let helper = root + "/Contents/Frameworks/Audio.app/Contents/MacOS/Audio"
        let input = AudioProcessDescriptor(
            processID: 999,
            bundleIdentifier: "advisory.only",
            executablePath: helper,
            isInputRunning: true,
            isOutputRunning: false
        )
        let sample = AudioProcessActivitySnapshot(processes: [input], owners: [], queryState: .valid)
        for copies: Int32 in [1, 2] {
            var reads: [Int32] = []
            let selected = CoreAudioProcessActivityProvider.selectOwners(
                sample,
                candidates: Int32(1)...500,
                parents: [],
                executable: { pid in
                    if pid == input.processID { return helper }
                    return pid <= copies ? root + "/Contents/MacOS/Unknown" : "/Applications/Unknown.app2/Contents/MacOS/Other"
                },
                metadata: { pid in
                    reads.append(pid)
                    return MeetingProcessOwner(processID: pid, bundleIdentifier: "example.app", bundlePath: root)
                }
            )
            XCTAssertEqual(reads, Array(1...copies))
            let resolved = MeetingAudioProcessResolver.resolvingOwners(selected)
            if copies == 1 {
                XCTAssertEqual(resolved.ownerActivity, [1: true])
            } else {
                XCTAssertEqual(resolved.ambiguousOwners, [1, 2])
                XCTAssertNil(MeetingAudioProcessResolver.activeOwnerInputByPID(snapshot: resolved, owning: { _ in true }))
            }
        }
    }

    func testSilentSampleRetainsEveryBrowserParentForInstalledWebApps() {
        let silent = Self.sample([])
        let browser = "/Applications/Chrome.app"
        let selected = CoreAudioProcessActivityProvider.selectOwners(
            silent,
            candidates: [1, 2, 3],
            parents: [1, 3],
            executable: { _ in browser + "/Contents/MacOS/Chrome" },
            metadata: { pid in
                .init(processID: pid, bundleIdentifier: "com.google.Chrome", bundlePath: browser)
            }
        )
        XCTAssertEqual(selected.owners.map(\.processID), [1, 3])
        XCTAssertEqual(MeetingAudioProcessResolver.resolvingOwners(selected).ownerActivity, [:])
    }

    func testMissingSecondBrowserDuringSilentReadCannotDisambiguateInstalledWebApp() {
        let silent = Self.sample([])
        let selected = CoreAudioProcessActivityProvider.selectOwners(
            silent,
            candidates: [1, 2],
            parents: [1, 2],
            executable: { pid in pid == 1 ? "/Applications/Chrome.app/Contents/MacOS/Chrome" : nil },
            metadata: { pid in .init(processID: pid, bundleIdentifier: "com.google.Chrome", bundlePath: "/Applications/Chrome.app") }
        )
        XCTAssertEqual(selected.queryState, .unknown)
        XCTAssertTrue(selected.owners.isEmpty)
    }

    func testExecutableReplacementDuringOwnerLookupIsUnknown() {
        let root = "/Applications/Zoom.app"
        let path = root + "/Contents/MacOS/Zoom"
        let zoom = AudioProcessDescriptor(
            processID: 2,
            bundleIdentifier: "us.zoom.xos",
            executablePath: path,
            isInputRunning: false,
            isOutputRunning: true
        )
        let sample = AudioProcessActivitySnapshot(processes: [zoom], owners: [], queryState: .valid)
        for changed: Int32 in [0, 1, 2] {
            var read = false
            let selected = CoreAudioProcessActivityProvider.selectOwners(
                sample,
                candidates: [1],
                parents: [],
                executable: { pid in read && changed == pid ? "/Applications/Other.app/Contents/MacOS/Other" : path },
                metadata: { pid in
                    read = true
                    return .init(processID: pid, bundleIdentifier: "us.zoom.xos", bundlePath: root)
                }
            )
            if changed == 0 {
                XCTAssertEqual(MeetingAudioProcessResolver.resolvingOwners(selected).ownerActivity, [1: false])
            } else {
                XCTAssertEqual(selected.queryState, .unknown)
                XCTAssertTrue(selected.owners.isEmpty)
            }
        }
    }

    @available(macOS 14.4, *)
    func testAggregateSilenceIsTheOnlyShortcutForHALDirectionReads() {
        var probes = 0
        let idle = CoreAudioProcessActivityProvider.audioDirections { selector in
            probes += 1
            XCTAssertEqual(selector, kAudioProcessPropertyIsRunning)
            return false
        }
        XCTAssertEqual(probes, 1)
        XCTAssertEqual(idle?.input, false)
        XCTAssertEqual(idle?.output, false)
        for aggregate: Bool? in [true, nil] {
            for audio in [(true, true), (true, false), (false, true), (false, false)] {
                let flags = CoreAudioProcessActivityProvider.audioDirections { selector in
                    switch selector {
                    case kAudioProcessPropertyIsRunning: return aggregate
                    case kAudioProcessPropertyIsRunningInput: return audio.0
                    case kAudioProcessPropertyIsRunningOutput: return audio.1
                    default: XCTFail("Unexpected property"); return nil
                    }
                }
                XCTAssertEqual(flags?.input, audio.0)
                XCTAssertEqual(flags?.output, audio.1)
            }
        }
        XCTAssertNil(CoreAudioProcessActivityProvider.audioDirections { _ in nil })
    }
}
#endif
