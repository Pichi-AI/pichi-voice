import ApplicationServices
@testable import FluidVoice_Debug
import Foundation
import os
import XCTest

/// Accessibility reads of the browser are replaced by a scripted sequence of outcomes.
private final class ScriptedBrowserReads: @unchecked Sendable {
    private let lock = NSLock()
    private var outcomes: [AXBrowserTabReader.ReadOutcome]
    private(set) var count = 0
    init(_ outcomes: [AXBrowserTabReader.ReadOutcome]) { self.outcomes = outcomes }
    func next() -> AXBrowserTabReader.ReadOutcome {
        self.lock.lock()
        defer { self.lock.unlock() }
        self.count += 1
        return self.outcomes.isEmpty ? .notFound("script-exhausted") : self.outcomes.removeFirst()
    }

    var reads: Int {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.count
    }
}

private final class ReaderClock {
    var now = Date(timeIntervalSince1970: 1_700_000_000)
}

@MainActor
final class MeetingBrowserTabReaderTests: XCTestCase {
    private let meeting = BrowserTabURL(host: "meet.google.com", path: "/abc-defg-hij")

    func testTimeoutOnALabelCannotCertifyTheEndOfTheCall() {
        for failure in [AXError.cannotComplete, .invalidUIElement] {
            var evidence = MeetingBrowserCallEvidence()
            evidence.observe(role: "AXHeading", label: "You left the meeting")
            evidence.observeControl(role: "AXButton") { $0 == kAXTitleAttribute ? (.noValue, nil) : (.success, "Rejoin") }
            XCTAssertEqual(evidence.state, .ended)
            evidence.observeControl(role: "AXButton") { $0 == kAXTitleAttribute ? (.attributeUnsupported, nil) : (failure, nil) }
            XCTAssertEqual(evidence.state, .unknown)
        }
    }

    func testRecordingCheckAfterAnOverlappingPollRequiresAFreshDocument() async {
        let entered = expectation(description: "Routine AX poll started")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let focus = AXBrowserTabReader(read: { _ in
            let n = calls.withLock { $0 += 1; return $0 }
            if n == 1 {
                entered.fulfill()
                XCTAssertEqual(release.wait(timeout: .now() + 4), .success)
            }
            return .found(BrowserTabURL(host: "example.com", path: n == 1 ? "/first" : "/replacement"))
        }, log: { _ in })
        let reader = MeetingModuleBrowserTabReader(legacy: focus, budget: .seconds(2))
        let first = Task { await reader.frontmostTabURL(bundleIdentifier: "com.google.Chrome", processID: 8) }
        await fulfillment(of: [entered], timeout: 2)
        // Release only once this task has actually suspended for a second read.
        let resume = Task { @MainActor in release.signal() }
        let fresh = await reader.frontmostTabURL(bundleIdentifier: "com.google.Chrome", processID: 8)
        let older = await first.value
        _ = await resume.value
        XCTAssertEqual(older?.path, "/first")
        XCTAssertEqual(fresh?.path, "/replacement")
        XCTAssertEqual(calls.withLock { $0 }, 2)
    }

    func testBlockedFocusReleasesTheCallerButKeepsTheSlotUntilTheReadDrains() async throws {
        let entered = expectation(description: "First lookup entered AX")
        let drained = expectation(description: "Expired AX lookup actually returned")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let counts = OSAllocatedUnfairLock(initialState: [Int32: Int]())
        let legacy = AXBrowserTabReader(
            read: { pid in
                let value = counts.withLock { values in
                    values[pid, default: 0] += 1
                    return values[pid]
                }
                if pid == 8, value == 1 {
                    entered.fulfill()
                    XCTAssertEqual(release.wait(timeout: .now() + 5), .success)
                    drained.fulfill()
                    return .found(BrowserTabURL(host: "expired.example", path: "/"))
                }
                return .found(BrowserTabURL(host: "current.example", path: "/"))
            },
            log: { _ in },
            independentProcesses: true
        )
        let reader = MeetingModuleBrowserTabReader(legacy: legacy, budget: .milliseconds(200))
        func read(_ pid: Int32) async -> BrowserTabURL? {
            await reader.frontmostTabURL(bundleIdentifier: "com.google.Chrome", processID: pid)
        }
        let first = Task { await read(8) }
        await fulfillment(of: [entered], timeout: 2)
        let expired = await first.value
        XCTAssertNil(expired)
        XCTAssertFalse(legacy.focusUnavailable(bundleIdentifier: "com.google.Chrome", processID: 8))
        for _ in 0..<30 {
            let duplicate = await read(8)
            XCTAssertNil(duplicate)
        }
        let other = await read(9)
        XCTAssertEqual(other?.host, "current.example")
        XCTAssertEqual(counts.withLock { $0 }, [8: 1, 9: 1])
        release.signal()
        await fulfillment(of: [drained], timeout: 2)
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        var fresh = await read(8)
        while fresh == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
            fresh = await read(8)
        }
        XCTAssertEqual(fresh?.host, "current.example")
        XCTAssertEqual(counts.withLock { $0[8] }, 2)
    }

    func testCancellationRetiresTheCallerWithoutAcceptingALateWindow() async {
        let entered = expectation(description: "Focus lookup started")
        let returned = expectation(description: "Cancelled read drained")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let legacy = AXBrowserTabReader(read: { _ in
            entered.fulfill()
            XCTAssertEqual(release.wait(timeout: .now() + 4), .success)
            returned.fulfill()
            return .missingFocusedWindow
        }, log: { _ in })
        let reader = MeetingModuleBrowserTabReader(legacy: legacy, budget: .seconds(10))
        let pending = Task { await reader.inputOwnerTab(bundleIdentifier: "com.google.Chrome", processID: 8) }
        await fulfillment(of: [entered], timeout: 2)
        pending.cancel()
        let result = await pending.value
        XCTAssertNil(result)
        release.signal()
        await fulfillment(of: [returned], timeout: 2)
        XCTAssertFalse(legacy.focusUnavailable(bundleIdentifier: "com.google.Chrome", processID: 8))
    }

    func testOneFrozenChromeCannotHideAnotherProcessInTheSameBundle() async {
        let clock = ReaderClock()
        let script = ScriptedBrowserReads([.timedOut, .timedOut, .found(meeting), .found(meeting)])
        let reader = AXBrowserTabReader(now: { clock.now }, read: { _ in script.next() }, log: { _ in })
        for _ in 0..<2 { _ = await reader.frontmostTabURL(bundleIdentifier: "com.google.Chrome", processID: 8) }
        let healthy = await reader.frontmostTabURL(bundleIdentifier: "com.google.Chrome", processID: 9)
        XCTAssertEqual(healthy, meeting)
        clock.now.addTimeInterval(0.5)
        let early = await reader.frontmostTabURL(bundleIdentifier: "com.google.Chrome", processID: 8)
        XCTAssertNil(early)
        XCTAssertEqual(script.reads, 3)
        clock.now.addTimeInterval(0.3)
        let recovered = await reader.frontmostTabURL(bundleIdentifier: "com.google.Chrome", processID: 8)
        XCTAssertEqual(recovered, meeting)
    }

    func testRepeatedStallsBackOffButAResponsiveEmptyWindowResetsTheCounter() async {
        let clock = ReaderClock()
        let script = ScriptedBrowserReads([.timedOut, .timedOut, .timedOut, .notFound("no window"), .timedOut, .found(meeting)])
        let reader = AXBrowserTabReader(now: { clock.now }, read: { _ in script.next() }, log: { _ in })
        func read() async -> BrowserTabURL? { await reader.frontmostTabURL(bundleIdentifier: "com.google.Chrome", processID: 8) }
        _ = await read()
        _ = await read()
        clock.now.addTimeInterval(0.8)
        _ = await read()
        clock.now.addTimeInterval(1)
        _ = await read()
        XCTAssertEqual(script.reads, 3)
        clock.now.addTimeInterval(0.6)
        _ = await read()
        _ = await read()
        let recovered = await read()
        XCTAssertEqual(recovered, meeting)
        XCTAssertEqual(script.reads, 6)
    }

    func testBrowserIsReadAgainAfterTheCircuitBreakerCoolsDown() async {
        let clock = ReaderClock()
        let script = ScriptedBrowserReads([.timedOut, .timedOut, .found(self.meeting)])
        let reader = AXBrowserTabReader(now: { clock.now }, read: { _ in script.next() }, log: { _ in })
        let first = await reader.frontmostTabURL(bundleIdentifier: "com.google.Chrome", processID: 8)
        let second = await reader.frontmostTabURL(bundleIdentifier: "com.google.Chrome", processID: 8)
        XCTAssertNil(first)
        XCTAssertNil(second)
        let tripped = await reader.frontmostTabURL(bundleIdentifier: "com.google.Chrome", processID: 8)
        XCTAssertNil(tripped)
        XCTAssertEqual(script.reads, 2, "A tripped browser is left alone while it may still be frozen")
        clock.now.addTimeInterval(AXBrowserTabReader.circuitBreakerCooldownSeconds + 1)
        let recovered = await reader.frontmostTabURL(bundleIdentifier: "com.google.Chrome", processID: 8)
        XCTAssertEqual(recovered, self.meeting)
        XCTAssertEqual(script.reads, 3)
    }

    func testFailedProbeAfterTheCoolDownTripsTheBreakerAgain() async {
        let clock = ReaderClock()
        let script = ScriptedBrowserReads([.timedOut, .timedOut, .timedOut, .found(self.meeting)])
        let reader = AXBrowserTabReader(now: { clock.now }, read: { _ in script.next() }, log: { _ in })
        _ = await reader.frontmostTabURL(bundleIdentifier: "com.google.Chrome", processID: 8)
        _ = await reader.frontmostTabURL(bundleIdentifier: "com.google.Chrome", processID: 8)
        clock.now.addTimeInterval(AXBrowserTabReader.circuitBreakerCooldownSeconds + 1)
        let probe = await reader.frontmostTabURL(bundleIdentifier: "com.google.Chrome", processID: 8)
        XCTAssertNil(probe)
        let afterProbe = await reader.frontmostTabURL(bundleIdentifier: "com.google.Chrome", processID: 8)
        XCTAssertNil(afterProbe)
        XCTAssertEqual(script.reads, 3, "One more timeout of a still frozen browser trips the breaker at once")
        // Another browser is never affected by a frozen one.
        let other = await reader.frontmostTabURL(bundleIdentifier: "com.apple.Safari", processID: 9)
        XCTAssertEqual(other, self.meeting)
    }

    func testBreakerTrippedWhileTheCallPageLoadsProbesBeforeTheConfirmDeadline() async {
        let clock = ReaderClock()
        let micEdge = clock.now
        let script = ScriptedBrowserReads([.timedOut, .timedOut, .found(self.meeting)])
        let reader = AXBrowserTabReader(now: { clock.now }, read: { _ in script.next() }, log: { _ in })
        var found: BrowserTabURL?
        var elapsed: TimeInterval = 0
        // The detector reads the browser about every 3 s while a mic edge can still confirm.
        while found == nil, elapsed + 3 <= MeetingAutoDetector.confirmDeadlineSeconds {
            elapsed += 3
            clock.now = micEdge.addingTimeInterval(elapsed)
            found = await reader.frontmostTabURL(bundleIdentifier: "com.google.Chrome", processID: 8)
        }
        XCTAssertEqual(found, self.meeting, "The call whose page load tripped the breaker can still be confirmed")
    }

    func testRepeatedReadsAreLoggedOnlyWhenTheOutcomeChanges() async {
        let other = BrowserTabURL(host: "example.com", path: "/")
        let script = ScriptedBrowserReads([.found(other), .found(other), .found(other), .found(self.meeting), .found(self.meeting), .found(other)])
        var lines: [String] = []
        let reader = AXBrowserTabReader(read: { _ in script.next() }, log: { lines.append($0) })
        for _ in 0..<6 {
            _ = await reader.frontmostTabURL(bundleIdentifier: "com.google.Chrome", processID: 8)
        }
        XCTAssertEqual(script.reads, 6)
        XCTAssertEqual(lines.count, 3, lines.joined(separator: "\n"))
        XCTAssertTrue(lines[1].contains("in-call=true"))
        XCTAssertFalse(lines.contains { $0.contains("example.com") }, "Hosts outside meetings are never logged")
    }
}
