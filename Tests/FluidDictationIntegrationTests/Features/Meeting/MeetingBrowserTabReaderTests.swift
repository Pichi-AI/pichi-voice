@testable import FluidVoice_Debug
import Foundation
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
