import Darwin
@testable import FluidVoice_Debug
import Foundation
import XCTest

@MainActor
final class MeetingBrowserTransportTests: XCTestCase {
    private var directory: String { "/private/tmp/\(UUID().uuidString)" }

    private func makeDirectory() throws -> String {
        let path = self.directory
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        self.addTeardownBlock { try FileManager.default.removeItem(atPath: path) }
        return path
    }

    private func mockHost(in path: String) {
        XCTAssertTrue(FileManager.default.createFile(atPath: path + "/pichi-meeting-host", contents: Data(), attributes: [.posixPermissions: 0o700]))
    }

    private func waitForSocket(_ path: String, present: Bool) async throws {
        for _ in 0..<100 {
            if FileManager.default.fileExists(atPath: path + "/events.sock") == present { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Socket did not reach expected state")
    }

    private nonisolated static func send(_ data: Data, to directory: String, end: Bool = true) -> Bool {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var flag: Int32 = 1
        var timeout = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &flag, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array((directory + "/events.sock").utf8) + [0]) }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        var response: UInt8 = 0
        return result == 0 &&
            data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, data.count) } == data.count &&
            (!end || shutdown(fd, SHUT_WR) == 0) && Darwin.read(fd, &response, 1) == 1 && response == 1
    }

    private func frame(_ session: UUID, sequence: Int = 1, provider: String = "google-meet") -> String {
        """
        {"version":1,"provider":"\(provider)","session":"\(session)","sequence":\(sequence),"phase":"connected",
         "mute":"muted","sharing":"active","participants":3,"activeSpeakers":1}
        """
    }

    func testFramedObservationThroughLocalSocketDoesNotTrustIdentityFields() async throws {
        let path = try self.makeDirectory()
        self.mockHost(in: path)
        let source = MeetingBrowserSignals(transport: MeetingBrowserTransport(directory: path) { actual, _ in
            actual == getpid() ? 42 : nil
        })
        let received = expectation(description: "Local observation")
        source.start { received.fulfill() }
        try await self.waitForSocket(path, present: true)
        let session = UUID()
        let body = self.frame(session)
        // Run the sender independently like Chrome. A blocking read on the UI
        // actor would prevent that actor from draining a burst of observations.
        let delivered = await Task.detached(priority: .userInitiated) {
            let bad = Data((body.dropLast() + ",\"pid\":9}").utf8)
            for _ in 0..<4 {
                if !Self.send(bad, to: path) { return false }
            }
            return Self.send(Data(body.utf8), to: path)
        }.value
        XCTAssertTrue(delivered)
        await self.fulfillment(of: [received], timeout: 1)
        guard case let .connected(event) = source.evidence(for: 42) else { return XCTFail("Missing observation") }
        XCTAssertEqual(event.session, session)
        XCTAssertEqual(event.sharing, .active)
        XCTAssertEqual(event.participants, 3)
        XCTAssertEqual(event.activeSpeakers, 1)
        XCTAssertEqual(source.evidence(for: 9), .absent)
        source.stop()
        try await self.waitForSocket(path, present: false)
        XCTAssertEqual(source.evidence(for: 42), .absent)
    }

    func testInvalidMessagesNeverReplaceOrRenewCurrentEvidence() {
        var moment: TimeInterval = 1
        let source = MeetingBrowserSignals(transport: nil, now: { moment })
        var wakes = 0
        source.start { wakes += 1 }
        defer { source.stop() }
        let id = UUID()
        let valid = self.frame(id, sequence: 3)
        for bad in [self.frame(id, sequence: 0), self.frame(id, provider: "unsupported"),
                    valid.replacingOccurrences(of: "muted", with: "unknown"),
                    valid.replacingOccurrences(of: "connected", with: "ended"),
                    valid.replacingOccurrences(of: "participants\":3", with: "participants\":0"),
                    valid.replacingOccurrences(of: "activeSpeakers\":1", with: "activeSpeakers\":65"),
                    valid.replacingOccurrences(of: "version\":1", with: "version\":2"),
                    String(valid.dropLast()) + ",\"url\":\"unwanted\"}", String(repeating: " ", count: 2049) + valid] {
            source.receive(8, data: Data(bad.utf8))
        }
        XCTAssertEqual(wakes, 0)
        source.receive(8, data: Data(valid.utf8))
        moment = 9
        source.receive(8, data: Data(self.frame(id, sequence: 2).utf8))
        source.receive(8, data: Data(self.frame(id, sequence: 4, provider: "zoom").utf8))
        source.receive(9, data: Data(self.frame(id, sequence: 4).utf8))
        XCTAssertEqual(source.evidence(for: 9), .absent)
        XCTAssertEqual(wakes, 1)
        moment = 11
        XCTAssertEqual(source.evidence(for: 8), .absent)
        for n in 1...25 { source.receive(Int32(n + 1), data: Data(self.frame(UUID()).utf8)) }
        XCTAssertEqual(source.evidence(for: 8), .ambiguous)
        moment = 22
        let fresh = self.frame(UUID(), provider: "zoom")
        source.receive(8, data: Data(fresh.utf8))
        source.forget(8)
        XCTAssertEqual(source.evidence(for: 8), .absent)
    }

    func testOnlyAuthenticatedCurrentBrowserMetadataReachesRecordingSubscribers() throws {
        let source = MeetingBrowserSignals(transport: nil)
        let id = UUID()
        var updates: [MeetingBrowserMuteSample] = []
        let chrome = MeetingApplicationIdentity(bundleIdentifier: "com.google.Chrome", processID: 42, displayName: "Chrome")
        let page = BrowserMuteFixture()
        let signal = page.event(1, "muted", pinned: true)
        let initial = source.observeMicrophone(id: id, application: chrome) { updates.append($0) }
        XCTAssertNil(initial)
        defer { source.removeMicrophone(id: id) }
        let values = try XCTUnwrap(JSONSerialization.jsonObject(with: signal) as? [String: Any])
        for (field, value) in [
            ("roomTag", "unrelated" as Any), ("provider", "zoom"), ("url", "unwanted"),
            ("pinned", "true"), ("sampledAtMs", -1), ("version", 1)
        ] {
            var invalid = values
            invalid[field] = value
            source.receive(42, data: try JSONSerialization.data(withJSONObject: invalid))
        }
        source.receive(42, data: page.event(1, "unmuted", delay: 1_000))
        source.receive(42, data: page.event(1, "muted", delay: -3_000))
        source.receive(42, data: Data(self.frame(UUID()).utf8))
        source.receive(99, data: BrowserMuteFixture().event(1, "unmuted"))
        XCTAssertTrue(updates.isEmpty)
        source.receive(42, data: signal)
        XCTAssertEqual(updates.count, 1)
        let update = try XCTUnwrap(updates.first)
        XCTAssertTrue(update.pinned)
        XCTAssertFalse(update.unique, "A second connected v1 tab must also prevent positive admission")
        XCTAssertTrue(update.matches(chrome, moduleID: "google-meet", document: "https://meet.google.com/abc-defg-hij?authuser=fixture"))
        XCTAssertFalse(update.matches(chrome, moduleID: "google-meet", document: "https://meet.google.com/xxx-yyyy-zzz"))
        source.removeMicrophone(id: id)
        source.receive(42, data: page.event(2, "unmuted"))
        XCTAssertEqual(updates.count, 1)
        XCTAssertEqual(source.evidence(for: 42), .absent)
    }

    func testKonturTalkV2MatchesOnlyTheInvitedTenantAndCaseSensitiveRoom() throws {
        let source = MeetingBrowserSignals(transport: nil)
        let chrome = MeetingApplicationIdentity(bundleIdentifier: BrowserMuteFixture.chrome, processID: 42, displayName: "Chrome")
        let page = BrowserMuteFixture(konturRoom: "team/sample-room")
        let id = UUID()
        var updates: [MeetingBrowserMuteSample] = []
        XCTAssertNil(source.observeMicrophone(id: id, application: chrome) { updates.append($0) })
        defer { source.removeMicrophone(id: id) }

        source.receive(42, data: page.event(1, "muted", delay: 11_000))
        source.receive(42, data: page.event(2, "unmuted", delay: 1_000))
        XCTAssertEqual(source.evidence(for: 42), .absent)
        source.receive(42, data: page.event(3, "muted", pinned: true))
        let sample = try XCTUnwrap(updates.first)
        XCTAssertTrue(sample.pinned)
        XCTAssertTrue(sample.matches(chrome, moduleID: page.provider, document: "https://TEAM.ktalk.ru/sample-room/?local=1#fragment"))
        for document in [
            "https://other.ktalk.ru/sample-room", "https://team.ktalk.ru/Sample-room",
            "http://team.ktalk.ru/sample-room", "https://team.ktalk.ru:444/sample-room",
            "https://team.ktalk.ru/other%2Fsample-room", "https://team.ktalk.ru/settings",
            "https://team.webex.com/meet/sample-room"
        ] {
            XCTAssertFalse(sample.matches(chrome, moduleID: page.provider, document: document), document)
        }
        // A later packet cannot redirect an existing session to a new room.
        var changed = try XCTUnwrap(JSONSerialization.jsonObject(with: page.event(4, "unmuted")) as? [String: Any])
        changed["roomTag"] = String(repeating: "a", count: 64)
        source.receive(42, data: try JSONSerialization.data(withJSONObject: changed))
        source.receive(42, data: page.event(2, "unmuted"))
        source.receive(42, data: page.event(4, "unmuted"))
        XCTAssertEqual(updates.map(\.signal.sequence), [3, 4])
        XCTAssertEqual(updates.map(\.signal.mute), [.muted, .unmuted])
        XCTAssertTrue(sample.samePage(as: try XCTUnwrap(updates.last)))
    }

    func testMicrophoneSubscriptionDoesNotObserveANonbrowserSelection() {
        let source = MeetingBrowserSignals(transport: nil)
        let id = UUID()
        let zoom = MeetingApplicationIdentity(bundleIdentifier: "us.zoom.xos", processID: 52, displayName: "Zoom")
        XCTAssertNil(source.observeMicrophone(id: id, application: zoom) { _ in XCTFail("Unrelated source") })
        source.receive(42, data: BrowserMuteFixture().event(1, "muted"))
        XCTAssertEqual(source.evidence(for: 42), .absent)
        source.removeMicrophone(id: id)
    }

    func testRegistrationAfterLaunchActivatesOnlyAnEnabledConsumerWithoutReplacingItsSocket() async throws {
        let path = try self.makeDirectory()
        let transport = MeetingBrowserTransport(directory: path) { actual, _ in actual == getpid() ? 42 : nil }
        let source = MeetingBrowserSignals(transport: transport)
        source.start {}
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path + "/events.sock"))
        self.mockHost(in: path)
        source.retryRegistrationIfNeeded()
        try await self.waitForSocket(path, present: true)
        let first = try FileManager.default.attributesOfItem(atPath: path + "/events.sock")[.systemFileNumber] as? NSNumber
        XCTAssertNotNil(first)
        source.retryRegistrationIfNeeded()
        let body = Data(self.frame(UUID()).utf8)
        let sent = await Task.detached { Self.send(body, to: path) }.value
        XCTAssertTrue(sent)
        let second = try FileManager.default.attributesOfItem(atPath: path + "/events.sock")[.systemFileNumber] as? NSNumber
        XCTAssertEqual(first, second)
        source.stop()
        try await self.waitForSocket(path, present: false)
        source.retryRegistrationIfNeeded()
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path + "/events.sock"))
    }

    func testMissingHostAndInsecureDirectoryDoNotOpenSocket() async throws {
        let path = try self.makeDirectory()
        let transport = MeetingBrowserTransport(directory: path)
        defer { transport.stop() }
        transport.start { _, _ in XCTFail("Unexpected message") }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path + "/events.sock"))
        XCTAssertEqual(chmod(path, 0o755), 0)
        self.mockHost(in: path)
        transport.start { _, _ in XCTFail("Unexpected message") }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path + "/events.sock"))
    }

    func testSameUserSenderCannotClaimChromePID() async throws {
        let path = try self.makeDirectory()
        self.mockHost(in: path)
        let transport = MeetingBrowserTransport(directory: path)
        transport.start { _, _ in XCTFail("Unexpected message") }
        try await self.waitForSocket(path, present: true)
        XCTAssertFalse(Self.send(Data(#"{"pid":12345}"#.utf8), to: path))
        transport.stop()
        try await self.waitForSocket(path, present: false)
    }

    func testBoundedReadsRecoverFromDisconnectAndStopDropsQueuedCallbacks() async throws {
        let path = try self.makeDirectory()
        self.mockHost(in: path)
        let transport = MeetingBrowserTransport(directory: path) { actual, helper in
            actual == getpid() && helper == path + "/pichi-meeting-host" ? 42 : nil
        }
        let expected = Data(repeating: 42, count: 2048)
        let received = expectation(description: "Message")
        transport.start { pid, data in
            XCTAssertEqual(pid, 42)
            XCTAssertEqual(data, expected)
            received.fulfill()
        }
        try await self.waitForSocket(path, present: true)
        XCTAssertFalse(Self.send(Data(), to: path))
        XCTAssertFalse(Self.send(expected + Data([0]), to: path))
        XCTAssertFalse(Self.send(Data([1]), to: path, end: false))
        XCTAssertTrue(Self.send(expected, to: path))
        await self.fulfillment(of: [received], timeout: 1)
        XCTAssertTrue(Self.send(Data([2]), to: path))
        transport.stop()
        try await self.waitForSocket(path, present: false)
        XCTAssertFalse(Self.send(expected, to: path))
    }
}
