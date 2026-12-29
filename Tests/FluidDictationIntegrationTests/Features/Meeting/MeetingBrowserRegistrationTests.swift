#if os(macOS)
import CryptoKit
import Darwin
@testable import FluidVoice_Debug
import Foundation
import XCTest

final class MeetingBrowserRegistrationTests: XCTestCase {
    private typealias Registration = MeetingBrowserRegistration

    private nonisolated struct Fixture: Sendable {
        let root: URL
        var source: URL { self.root.appendingPathComponent("Contents/Helpers/pichi-meeting-host") }
        var support: URL { self.root.appendingPathComponent("Я 🎙") }
        var bridge: URL { self.support.appendingPathComponent("PichiMeetingBridge") }
        var host: URL { self.bridge.appendingPathComponent("pichi-meeting-host") }
        var receipt: URL { self.bridge.appendingPathComponent("installed.sha256") }
        var chrome: URL { self.support.appendingPathComponent("Google/Chrome/NativeMessagingHosts") }
        var manifest: URL { self.chrome.appendingPathComponent("ai.pichi.voice.meetings.json") }
        var registration: Registration { Registration(support: self.support, bundleURL: self.root, trusted: { _ in true }) }

        func directory(_ url: URL) throws {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }

        func mode(_ url: URL) throws -> Int {
            let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
            return try XCTUnwrap(attrs[.posixPermissions] as? NSNumber).intValue
        }

        func files(_ url: URL) throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: url.path).sorted()
        }
    }

    private func fixture() throws -> Fixture {
        let root = URL(fileURLWithPath: "/private/tmp/" + UUID().uuidString)
        let fixture = Fixture(root: root)
        try fixture.directory(root)
        self.addTeardownBlock { try FileManager.default.removeItem(at: root) }
        try fixture.directory(fixture.support)
        try fixture.directory(fixture.source.deletingLastPathComponent())
        try Data("synthetic helper".utf8).write(to: fixture.source)
        XCTAssertEqual(chmod(fixture.source.path, 0o755), 0)
        return fixture
    }

    @MainActor
    func testSetupActionRegistersBeforeOpeningChromeAndRequiresRealEvidenceForConnectedState() async throws {
        let fixture = try self.fixture()
        let application = fixture.root.appendingPathComponent("Google Chrome.app")
        var now = 12.0
        let signals = MeetingBrowserSignals(transport: nil, now: { now })
        signals.start {}
        defer { signals.stop() }
        var attempts = 0
        let model = MeetingBrowserSetup(registration: fixture.registration, signals: signals, browser: { application }) { url, browser in
            attempts += 1
            XCTAssertEqual(fixture.registration.status(), .ready)
            XCTAssertEqual(browser, application)
            XCTAssertEqual(url.absoluteString, "https://chromewebstore.google.com/detail/pichi-voice/meljhadhpchgnbnclhchopgnilnimncc")
            if attempts == 1 { throw CocoaError(.fileReadUnknown) }
        }
        await model.refresh()
        XCTAssertEqual(model.state, .absent)
        XCTAssertEqual(model.state.action, "Install in Chrome")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.bridge.path))
        await model.perform()
        XCTAssertEqual(model.state, .openFailed)
        let identity = try Data(contentsOf: fixture.receipt)
        await model.perform()
        XCTAssertEqual(model.state, .ready)
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(model.state.action, "Check connection")
        XCTAssertTrue(model.state.showsListing)
        await model.perform()
        XCTAssertEqual(attempts, 2, "A status check must not open Chrome or reinstall anything")
        XCTAssertEqual(try Data(contentsOf: fixture.receipt), identity)
        let packet = """
        {"version":1,"provider":"google-meet","session":"\(UUID().uuidString)","sequence":1,
         "phase":"connected","mute":"muted","sharing":"unknown","participants":null,"activeSpeakers":null}
        """
        signals.receive(23, data: Data(packet.utf8))
        await model.refresh()
        XCTAssertEqual(model.state, .connected)
        now += 10
        await model.perform()
        XCTAssertEqual(model.state, .ready)
        XCTAssertEqual(attempts, 2)
    }

    @MainActor
    func testSetupNeverTakesOverAnotherExtensionOrRegistersWithoutChrome() async throws {
        let fixture = try self.fixture()
        var installed = false
        let model = MeetingBrowserSetup(registration: fixture.registration, signals: MeetingBrowserSignals(transport: nil),
                                        browser: { installed ? fixture.root : nil }) { _, _ in XCTFail("Unexpected store launch") }
        await model.refresh()
        XCTAssertEqual(model.state, .noChrome)
        await model.perform()
        XCTAssertEqual(try fixture.files(fixture.support), [])
        installed = true
        await model.perform()
        XCTAssertEqual(model.state, .absent)
        let cancelled = Task { @MainActor in await model.perform() }
        cancelled.cancel()
        await cancelled.value
        XCTAssertEqual(try fixture.files(fixture.support), [])
        try fixture.directory(fixture.chrome)
        let other = Data("existing connector".utf8)
        try other.write(to: fixture.manifest)
        XCTAssertEqual(chmod(fixture.manifest.path, 0o600), 0)
        await model.perform()
        XCTAssertEqual(model.state, .failed)
        await model.perform()
        XCTAssertEqual(model.state, .other)
        XCTAssertEqual(try Data(contentsOf: fixture.manifest), other)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.bridge.path))
    }

    @MainActor
    func testExistingDeveloperInstallationCanOpenTheListingWithoutChangingTheTrustedExtension() async throws {
        let fixture = try self.fixture()
        try fixture.directory(fixture.chrome)
        let original = Data("existing connector".utf8)
        try original.write(to: fixture.manifest)
        XCTAssertEqual(chmod(fixture.manifest.path, 0o600), 0)
        var openings: [URL] = []
        let model = MeetingBrowserSetup(
            registration: fixture.registration, signals: MeetingBrowserSignals(transport: nil), browser: { fixture.root }
        ) { url, _ in
            openings.append(url)
            if openings.count == 1 { throw CocoaError(.fileReadUnknown) }
        }
        XCTAssertFalse(model.state.showsListing)
        await model.visitListing()
        XCTAssertTrue(openings.isEmpty)
        await model.refresh()
        XCTAssertEqual(model.state, .other)
        XCTAssertTrue(model.state.showsListing)
        await model.visitListing()
        XCTAssertEqual(model.state, .listingFailed)
        XCTAssertTrue(model.state.showsListing)
        await model.visitListing()
        XCTAssertEqual(model.state, .other)
        XCTAssertEqual(openings, [Registration.storeURL, Registration.storeURL])
        XCTAssertEqual(try Data(contentsOf: fixture.manifest), original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.bridge.path))
    }

    func testStoreRegistrationProducesOnlyThePinnedOriginAndMatchesTheInstallerReceipt() throws {
        let fixture = try self.fixture()
        let registration = fixture.registration
        XCTAssertEqual(registration.status(), .absent)
        XCTAssertEqual(try fixture.files(fixture.support), [])
        try registration.install()
        XCTAssertEqual(registration.status(), .ready)
        XCTAssertEqual(try fixture.files(fixture.chrome), [fixture.manifest.lastPathComponent])
        XCTAssertEqual(try fixture.files(fixture.bridge), ["installed.sha256", "pichi-meeting-host"])
        XCTAssertEqual(try fixture.mode(fixture.bridge), 0o700)
        XCTAssertEqual(try fixture.mode(fixture.host), 0o700)
        XCTAssertEqual(try fixture.mode(fixture.receipt), 0o600)
        XCTAssertEqual(try fixture.mode(fixture.manifest), 0o600)
        let bytes = try Data(contentsOf: fixture.host)
        XCTAssertEqual(bytes, try Data(contentsOf: fixture.source))
        let configuration = try Data(contentsOf: fixture.manifest)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: configuration) as? [String: Any])
        XCTAssertEqual(object["name"] as? String, "ai.pichi.voice.meetings")
        XCTAssertEqual(object["type"] as? String, "stdio")
        XCTAssertEqual(object["path"] as? String, fixture.host.path)
        XCTAssertEqual(object["allowed_origins"] as? [String], ["chrome-extension://meljhadhpchgnbnclhchopgnilnimncc/"])
        XCTAssertEqual(Registration.storeURL.absoluteString, "https://chromewebstore.google.com/detail/pichi-voice/meljhadhpchgnbnclhchopgnilnimncc")
        XCTAssertTrue(configuration.allSatisfy { $0 < 128 })
        XCTAssertEqual(configuration.last, 10)
        let receipt = SHA256.hash(data: bytes + configuration).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(try String(contentsOf: fixture.receipt, encoding: .utf8), receipt)
    }

    func testRepeatWhileListeningPreservesInodesAndNeverUpdatesTheRunningHelper() throws {
        let fixture = try self.fixture()
        try fixture.directory(fixture.bridge)
        try fixture.registration.install()
        let fd = open(fixture.bridge.path, O_RDONLY | O_DIRECTORY | O_EXLOCK | O_NONBLOCK)
        guard fd >= 0 else { return XCTFail("Could not simulate the listener") }
        defer { close(fd) }
        let paths = [fixture.host, fixture.manifest, fixture.receipt]
        func identities() throws -> [UInt64] {
            try paths.map { url in
                let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
                return try XCTUnwrap(attributes[.systemFileNumber] as? NSNumber).uint64Value
            }
        }
        let before = try identities()
        try Data("a different build".utf8).write(to: fixture.source)
        try fixture.registration.install()
        XCTAssertEqual(fixture.registration.status(), .ready)
        XCTAssertEqual(try identities(), before)
        XCTAssertEqual(try String(contentsOf: fixture.host, encoding: .utf8), "synthetic helper")
    }

    func testCurrentOwnerLockRejectsACompetingFirstInstall() throws {
        let fixture = try self.fixture()
        try fixture.directory(fixture.bridge)
        let fd = open(fixture.bridge.path, O_RDONLY | O_DIRECTORY | O_EXLOCK | O_NONBLOCK)
        guard fd >= 0 else { return XCTFail("Could not acquire the directory lock") }
        defer { close(fd) }
        XCTAssertThrowsError(try fixture.registration.install())
        XCTAssertEqual(try fixture.files(fixture.bridge), [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.chrome.path))
    }

    func testAReceiptAloneCannotAuthorizeTheInstalledHelperOrUnsafeMode() throws {
        let fixture = try self.fixture()
        try fixture.registration.install()
        let untrusted = Registration(support: fixture.support, bundleURL: fixture.root, trusted: { $0 != fixture.host })
        XCTAssertEqual(untrusted.status(), .otherInstallation)
        XCTAssertThrowsError(try untrusted.install())
        XCTAssertEqual(chmod(fixture.bridge.path, 0o755), 0)
        XCTAssertEqual(fixture.registration.status(), .otherInstallation)
        XCTAssertThrowsError(try fixture.registration.install())
        XCTAssertEqual(try fixture.mode(fixture.bridge), 0o755)
        XCTAssertEqual(chmod(fixture.bridge.path, 0o700), 0)
        XCTAssertEqual(chmod(fixture.manifest.path, 0o666), 0)
        XCTAssertThrowsError(try fixture.registration.install())
        XCTAssertEqual(try fixture.mode(fixture.manifest), 0o666)
    }

    func testForeignOriginAndExistingDeveloperRegistrationAreNeverReplaced() throws {
        let fixture = try self.fixture()
        try fixture.registration.install()
        let config = try String(contentsOf: fixture.manifest, encoding: .utf8)
        let other = config.replacingOccurrences(of: Registration.extensionID, with: String(repeating: "b", count: 32))
        let bytes = try Data(contentsOf: fixture.host)
        try other.write(to: fixture.manifest, atomically: false, encoding: .utf8)
        let receipt = SHA256.hash(data: bytes + Data(other.utf8)).map { String(format: "%02x", $0) }.joined()
        try receipt.write(to: fixture.receipt, atomically: false, encoding: .utf8)
        XCTAssertEqual(fixture.registration.status(), .otherInstallation)
        XCTAssertThrowsError(try fixture.registration.install())
        XCTAssertEqual(try Data(contentsOf: fixture.host), bytes)
        XCTAssertEqual(try String(contentsOf: fixture.manifest, encoding: .utf8), other)
        XCTAssertEqual(try String(contentsOf: fixture.receipt, encoding: .utf8), receipt)
    }

    func testForeignFilesChangedHostReceiptAndSymlinksAreNeverRepairedInPlace() throws {
        for destination in [\Fixture.host, \Fixture.receipt, \Fixture.manifest] {
            let fixture = try self.fixture()
            try fixture.registration.install()
            let url = fixture[keyPath: destination]
            let original = try Data(contentsOf: url)
            try Data("modified".utf8).write(to: url)
            XCTAssertEqual(fixture.registration.status(), .otherInstallation)
            XCTAssertThrowsError(try fixture.registration.install())
            XCTAssertEqual(try Data(contentsOf: url), Data("modified".utf8))
            let other = fixture.root.appendingPathComponent("other")
            try original.write(to: other)
            try FileManager.default.removeItem(at: url)
            try FileManager.default.createSymbolicLink(at: url, withDestinationURL: other)
            XCTAssertEqual(fixture.registration.status(), .otherInstallation)
            XCTAssertThrowsError(try fixture.registration.install())
            XCTAssertEqual(try Data(contentsOf: other), original)
            XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: url.path), other.path)
        }
    }

    func testMissingUntrustedNonExecutableAndRedirectedHelpersPreventRegistration() throws {
        let fixture = try self.fixture()
        let realTrust = Registration(support: fixture.support, bundleURL: fixture.root)
        XCTAssertEqual(realTrust.status(), .unavailable)
        XCTAssertThrowsError(try realTrust.install())
        XCTAssertEqual(chmod(fixture.source.path, 0o600), 0)
        XCTAssertEqual(fixture.registration.status(), .unavailable)
        XCTAssertThrowsError(try fixture.registration.install())
        try FileManager.default.removeItem(at: fixture.source)
        XCTAssertThrowsError(try fixture.registration.install())
        let outside = fixture.root.appendingPathComponent("outside")
        try Data("not the helper".utf8).write(to: outside)
        XCTAssertEqual(chmod(outside.path, 0o700), 0)
        try FileManager.default.createSymbolicLink(at: fixture.source, withDestinationURL: outside)
        XCTAssertThrowsError(try fixture.registration.install())
        XCTAssertEqual(try fixture.files(fixture.support), [])
    }

    func testExistingUnknownBridgeAndRedirectedAncestorsBlockInstallation() throws {
        let fixture = try self.fixture()
        try fixture.directory(fixture.bridge)
        let sentinel = fixture.bridge.appendingPathComponent("events.sock")
        try Data("another process".utf8).write(to: sentinel)
        XCTAssertEqual(fixture.registration.status(), .otherInstallation)
        XCTAssertThrowsError(try fixture.registration.install())
        XCTAssertEqual(try String(contentsOf: sentinel, encoding: .utf8), "another process")
        for location in ["PichiMeetingBridge", "Google", "Google/Chrome", "Google/Chrome/NativeMessagingHosts"] {
            let linked = try self.fixture()
            let target = linked.root.appendingPathComponent("target")
            let path = linked.support.appendingPathComponent(location)
            try linked.directory(path.deletingLastPathComponent())
            try linked.directory(target)
            try FileManager.default.createSymbolicLink(at: path, withDestinationURL: target)
            XCTAssertEqual(linked.registration.status(), .otherInstallation)
            XCTAssertThrowsError(try linked.registration.install())
            XCTAssertEqual(try linked.files(target), [])
        }
    }

    func testFailedVerificationOrRacedManifestRollsBackOnlyThisAttempt() throws {
        let fixture = try self.fixture()
        let rejected = Registration(support: fixture.support, bundleURL: fixture.root, trusted: { $0 == fixture.source })
        XCTAssertThrowsError(try rejected.install())
        XCTAssertEqual(try fixture.files(fixture.bridge), [])
        XCTAssertEqual(try fixture.files(fixture.chrome), [])
        let racing = Registration(support: fixture.support, bundleURL: fixture.root) { url in
            if url == fixture.host {
                do {
                    try Data("already owned".utf8).write(to: fixture.manifest, options: .withoutOverwriting)
                } catch { return false }
            }
            return true
        }
        XCTAssertThrowsError(try racing.install())
        XCTAssertEqual(try fixture.files(fixture.bridge), [])
        XCTAssertEqual(try fixture.files(fixture.chrome), [fixture.manifest.lastPathComponent])
        XCTAssertEqual(try String(contentsOf: fixture.manifest, encoding: .utf8), "already owned")
    }

    func testRollbackDoesNotUnlinkAReplacementHelper() throws {
        let fixture = try self.fixture()
        let raced = Registration(support: fixture.support, bundleURL: fixture.root) { url in
            if url != fixture.host { return true }
            do {
                try Data("new owner".utf8).write(to: url, options: .atomic)
            } catch { return false }
            return true
        }
        XCTAssertThrowsError(try raced.install())
        XCTAssertEqual(try fixture.files(fixture.chrome), [])
        XCTAssertEqual(try fixture.files(fixture.bridge), [fixture.host.lastPathComponent])
        XCTAssertEqual(try String(contentsOf: fixture.host, encoding: .utf8), "new owner")
    }

    func testSocketLengthAndCancellationRejectBeforePublishing() async throws {
        let fixture = try self.fixture()
        let long = fixture.support.appendingPathComponent(String(repeating: "x", count: 80))
        try fixture.directory(long)
        let unavailable = Registration(support: long, bundleURL: fixture.root, trusted: { _ in true })
        XCTAssertEqual(unavailable.status(), .unavailable)
        XCTAssertThrowsError(try unavailable.install())
        XCTAssertEqual(try fixture.files(long), [])
        let cancelled = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            try fixture.registration.install()
        }
        do {
            try await cancelled.value
            XCTFail("Cancelled registration published a helper")
        } catch is CancellationError {}
        XCTAssertEqual(try fixture.files(fixture.support), [long.lastPathComponent])
    }
}
#endif
