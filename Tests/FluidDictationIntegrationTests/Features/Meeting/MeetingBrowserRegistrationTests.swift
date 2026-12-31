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
        var updater: Registration {
            Registration(support: self.support, bundleURL: self.root, permitsUpdate: { _, _ in true }, trusted: { _ in true })
        }

        func prepareUpgrade() throws {
            try self.registration.install()
            try Data("new signed helper".utf8).write(to: self.source)
            guard chmod(self.source.path, 0o755) == 0 else { throw CocoaError(.fileWriteNoPermission) }
        }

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

    func testOnlyAnExplicitlyCompatibleNewerHostForThisMacAndBuildCanReplaceTheOldOne() {
        let old = [
            "CFBundleIdentifier": "ai.pichi.voice.meetings", "CFBundleExecutable": "pichi-meeting-host",
            "CFBundleVersion": "148", "CFBundleShortVersionString": "0.9.5", "LSMinimumSystemVersion": "15.0",
            "PichiMeetingHostUpdateProtocol": "shared-executable-lock-v1"
        ]
        var next = old
        next["CFBundleVersion"] = "149"
        func permits(_ current: [String: String], _ candidate: [String: String], app: [String: String] = [:]) -> Bool {
            MeetingBrowserHostUpdatePolicy.compatible(
                old: current,
                new: candidate,
                app: app.isEmpty ? candidate : app,
                system: OperatingSystemVersion(majorVersion: 15, minorVersion: 1, patchVersion: 0)
            )
        }
        XCTAssertTrue(permits(old, next))
        XCTAssertFalse(permits(next, next))
        XCTAssertFalse(permits(next, old))
        XCTAssertFalse(permits(old, next, app: old))
        for key in ["PichiMeetingHostUpdateProtocol", "CFBundleVersion", "CFBundleShortVersionString", "CFBundleExecutable", "CFBundleIdentifier"] {
            XCTAssertFalse(permits(old.filter { $0.key != key }, next), key)
            XCTAssertFalse(permits(old, next.filter { $0.key != key }), key)
        }
        for (key, value) in [
            ("CFBundleVersion", "00149"), ("CFBundleVersion", "1.2"), ("CFBundleVersion", "-1"),
            ("CFBundleShortVersionString", "0.9.4"), ("CFBundleShortVersionString", "0.9.x"),
            ("PichiMeetingHostUpdateProtocol", "unknown"), ("LSMinimumSystemVersion", "15.1.1"),
            ("LSMinimumSystemVersion", ""), ("CFBundleIdentifier", "other")
        ] {
            var invalid = next
            invalid[key] = value
            XCTAssertFalse(permits(old, invalid), key)
        }
    }

    func testAutomaticRefreshNeverInstallsOrTakesOverAnotherRegistration() throws {
        let f = try self.fixture()
        _ = try? f.updater.updateIfNeeded()
        XCTAssertEqual(try f.files(f.support), [])
        try f.prepareUpgrade()
        let old = try Data(contentsOf: f.host)
        let manifest = try Data(contentsOf: f.manifest)
        let receipt = try Data(contentsOf: f.receipt)
        // A valid receipt is insufficient without supported signed build metadata.
        try f.registration.updateIfNeeded()
        XCTAssertEqual(try Data(contentsOf: f.host), old)
        let other = Data(try XCTUnwrap(String(data: manifest, encoding: .utf8))
            .replacingOccurrences(of: Registration.extensionID, with: String(repeating: "a", count: 32)).utf8)
        try other.write(to: f.manifest)
        try Data(SHA256.hash(data: old + other).map { String(format: "%02x", $0) }.joined().utf8).write(to: f.receipt)
        XCTAssertEqual(f.updater.status(), .otherInstallation)
        try f.updater.updateIfNeeded()
        XCTAssertEqual(f.updater.status(), .otherInstallation)
        XCTAssertEqual(try Data(contentsOf: f.manifest), other)
        XCTAssertEqual(try Data(contentsOf: f.host), old)
        XCTAssertNotEqual(try Data(contentsOf: f.receipt), receipt)
    }

    func testHostRotationPreservesManifestAndAtomicallyReplacesTheReceipt() throws {
        let f = try self.fixture()
        try f.prepareUpgrade()
        let manifest = try Data(contentsOf: f.manifest)
        let oldReceipt = try Data(contentsOf: f.receipt)
        let files = try f.files(f.support).sorted()
        func identity(_ path: URL) throws -> UInt64 {
            let values = try FileManager.default.attributesOfItem(atPath: path.path)
            return try XCTUnwrap(values[.systemFileNumber] as? NSNumber).uint64Value
        }
        let before = try identity(f.manifest)
        try f.updater.updateIfNeeded()
        let installed = try identity(f.host)
        XCTAssertEqual(try identity(f.manifest), before)
        XCTAssertEqual(try Data(contentsOf: f.manifest), manifest)
        XCTAssertEqual(try Data(contentsOf: f.host), try Data(contentsOf: f.source))
        XCTAssertNotEqual(try Data(contentsOf: f.receipt), oldReceipt)
        XCTAssertEqual(f.registration.status(), .ready)
        XCTAssertEqual(try f.mode(f.host), 0o700)
        XCTAssertEqual(try f.mode(f.receipt), 0o600)
        XCTAssertEqual(try f.mode(f.bridge), 0o700)
        try f.updater.updateIfNeeded()
        XCTAssertEqual(try identity(f.host), installed)
        XCTAssertEqual(try f.files(f.support).sorted(), files)
    }

    func testHostRotationDefersToEitherAnActiveChromeHelperOrTheExistingListener() throws {
        let f = try self.fixture()
        try f.prepareUpgrade()
        let paths = [f.manifest, f.host, f.receipt]
        let original = try paths.map { try Data(contentsOf: $0) }
        let names = try f.files(f.support)
        for (url, flags) in [(f.bridge, O_DIRECTORY | O_EXLOCK), (f.host, O_SHLOCK)] {
            let fd = open(url.path, O_RDONLY | flags | O_NONBLOCK)
            guard fd >= 0 else { return XCTFail("Fixture could not hold the shared resource") }
            defer { close(fd) }
            _ = try? f.updater.updateIfNeeded()
            XCTAssertEqual(try paths.map { try Data(contentsOf: $0) }, original)
            XCTAssertEqual(try f.files(f.support), names)
            XCTAssertEqual(f.registration.status(), .ready)
        }
        let foreign = f.bridge.appendingPathComponent("events.sock")
        try Data("preserve".utf8).write(to: foreign)
        _ = try? f.updater.updateIfNeeded()
        XCTAssertEqual(try paths.map { try Data(contentsOf: $0) }, original)
        XCTAssertEqual(try Data(contentsOf: foreign), Data("preserve".utf8))
    }

    func testRacedStoreManifestAndFailedPostSwapTrustPreserveTheOriginalPair() throws {
        for race in [false, true] {
            let f = try self.fixture()
            try f.prepareUpgrade()
            let old = try Data(contentsOf: f.host)
            let receipt = try Data(contentsOf: f.receipt)
            let contents = try f.files(f.support)
            let manifest = try Data(contentsOf: f.manifest)
            let other = Data("unrelated owner".utf8)
            let updater = Registration(support: f.support, bundleURL: f.root, permitsUpdate: { _, _ in true }, trusted: { url in
                if race, url != f.source, url != f.host { try? other.write(to: f.manifest) }
                return url != f.host || (try? Data(contentsOf: url)) == old
            })
            XCTAssertThrowsError(try updater.updateIfNeeded())
            XCTAssertEqual(try Data(contentsOf: f.host), old)
            XCTAssertEqual(try Data(contentsOf: f.receipt), receipt)
            XCTAssertEqual(try Data(contentsOf: f.manifest), race ? other : manifest)
            XCTAssertEqual(try f.files(f.support), contents)
            XCTAssertEqual(f.registration.status(), race ? .otherInstallation : .ready)
        }
    }

    func testMovingTheRegistrationAtEitherExchangeRestoresTheOriginalOwnerAndLeavesTheNewOwnerUntouched() throws {
        for movedAt in ["pichi-meeting-host", "installed.sha256"] {
            let f = try self.fixture()
            try f.prepareUpgrade()
            let original = f.support.appendingPathComponent("previous")
            let oldHost = try Data(contentsOf: f.host)
            let oldReceipt = try Data(contentsOf: f.receipt)
            let oldManifest = try Data(contentsOf: f.manifest)
            let newHost = Data("independent installation".utf8)
            let newReceipt = Data("different receipt".utf8)
            var changed = false
            XCTAssertThrowsError(try f.updater.updateIfNeeded { name in
                guard name == movedAt else { return }
                try FileManager.default.moveItem(at: f.bridge, to: original)
                try f.directory(f.bridge)
                try newHost.write(to: f.host)
                try newReceipt.write(to: f.receipt)
                changed = true
            })
            XCTAssertTrue(changed, movedAt)
            XCTAssertEqual(try Data(contentsOf: f.host), newHost)
            XCTAssertEqual(try Data(contentsOf: f.receipt), newReceipt)
            XCTAssertEqual(try Data(contentsOf: f.manifest), oldManifest)
            XCTAssertEqual(try Data(contentsOf: original.appendingPathComponent(f.host.lastPathComponent)), oldHost)
            XCTAssertEqual(try Data(contentsOf: original.appendingPathComponent(f.receipt.lastPathComponent)), oldReceipt)
            for directory in [original, f.bridge] {
                XCTAssertEqual(try f.files(directory), ["installed.sha256", "pichi-meeting-host"])
            }
        }
    }

    func testReceiptFailureAfterTheBinaryExchangeRollsBackAndPermitsRetry() throws {
        let f = try self.fixture()
        try f.prepareUpgrade()
        let pair = try [f.host, f.receipt].map { try Data(contentsOf: $0) }
        var sawExchange = false
        XCTAssertThrowsError(try f.updater.updateIfNeeded { name in
            guard name == "installed.sha256" else { return }
            sawExchange = try Data(contentsOf: f.host) == Data(contentsOf: f.source)
            throw CocoaError(.fileWriteOutOfSpace)
        })
        XCTAssertTrue(sawExchange)
        XCTAssertEqual(try [f.host, f.receipt].map { try Data(contentsOf: $0) }, pair)
        XCTAssertEqual(try f.files(f.bridge), ["installed.sha256", "pichi-meeting-host"])
        XCTAssertEqual(f.registration.status(), .ready)
        try f.updater.updateIfNeeded()
        XCTAssertEqual(try Data(contentsOf: f.host), try Data(contentsOf: f.source))
    }

    func testInterruptedRotationOnlyCompletesAProvenPairForTheExactBundledVersion() throws {
        for phase in ["prepared", "binary", "receipt", "foreign", "changed version"] {
            let f = try self.fixture()
            try f.prepareUpgrade()
            let oldHost = try Data(contentsOf: f.host)
            let oldReceipt = try Data(contentsOf: f.receipt)
            let replacement = try Data(contentsOf: f.source)
            let config = try Data(contentsOf: f.manifest)
            let digest = Data(SHA256.hash(data: replacement + config).map { String(format: "%02x", $0) }.joined().utf8)
            let names = try Registration.rotationNames(for: digest)
            let otherHost = f.bridge.appendingPathComponent(names.host)
            let otherReceipt = f.bridge.appendingPathComponent(names.receipt)
            try (phase == "prepared" ? replacement : oldHost).write(to: otherHost)
            try (phase == "receipt" ? oldReceipt : digest).write(to: otherReceipt)
            if phase != "prepared" { try replacement.write(to: f.host) }
            if phase == "receipt" { try digest.write(to: f.receipt) }
            if phase == "foreign" { try Data("unknown".utf8).write(to: otherReceipt) }
            if phase == "changed version" { try Data("different".utf8).write(to: f.source) }
            for url in [f.host, otherHost] { XCTAssertEqual(chmod(url.path, 0o700), 0) }
            for url in [f.receipt, otherReceipt] { XCTAssertEqual(chmod(url.path, 0o600), 0) }
            if phase == "foreign" || phase == "changed version" {
                let paths = [f.host, f.receipt, otherHost, otherReceipt]
                let expected = try paths.map { try Data(contentsOf: $0) }
                _ = try? f.updater.updateIfNeeded()
                XCTAssertEqual(try paths.map { try Data(contentsOf: $0) }, expected)
                XCTAssertEqual(f.registration.status(), .otherInstallation)
            } else {
                try f.updater.updateIfNeeded()
                XCTAssertEqual(f.registration.status(), .ready, phase)
                XCTAssertEqual(try Data(contentsOf: f.host), replacement)
                XCTAssertEqual(try Data(contentsOf: f.receipt), digest)
                XCTAssertEqual(try f.files(f.bridge), ["installed.sha256", "pichi-meeting-host"])
            }
            XCTAssertEqual(try Data(contentsOf: f.manifest), config)
        }
    }

    func testCancelledHostRefreshKeepsBothFilesAndReleasesTheLock() async throws {
        let f = try self.fixture()
        try f.prepareUpgrade()
        let old = try Data(contentsOf: f.host)
        let contents = try f.files(f.support)
        let cancelled = Task.detached {
            let updater = Registration(support: f.support, bundleURL: f.root, permitsUpdate: { _, _ in true }, trusted: { url in
                if url != f.source, url != f.host { withUnsafeCurrentTask { $0?.cancel() } }
                return true
            })
            try updater.updateIfNeeded()
        }
        do {
            try await cancelled.value
            XCTFail("Cancelled host update committed")
        } catch is CancellationError {}
        XCTAssertEqual(try Data(contentsOf: f.host), old)
        XCTAssertEqual(try f.files(f.support), contents)
        XCTAssertEqual(f.registration.status(), .ready)
        try f.updater.updateIfNeeded()
        XCTAssertEqual(try Data(contentsOf: f.host), try Data(contentsOf: f.source))
    }

    func testRotationNeverBorrowsALockForAnotherDirectoryOrReleasesItsCaller() throws {
        let f = try self.fixture()
        try f.prepareUpgrade()
        let old = try Data(contentsOf: f.host)
        let other = open(f.support.path, O_RDONLY | O_DIRECTORY | O_EXLOCK | O_NONBLOCK)
        guard other >= 0 else { return XCTFail("No unrelated lock") }
        defer { close(other) }
        try f.updater.updateIfNeeded(listenerLock: other)
        XCTAssertEqual(try Data(contentsOf: f.host), old)

        let active = open(f.bridge.path, O_RDONLY | O_DIRECTORY | O_EXLOCK | O_NONBLOCK)
        guard active >= 0 else { return XCTFail("No listener lock") }
        defer { close(active) }
        try f.updater.updateIfNeeded(listenerLock: active)
        XCTAssertEqual(try Data(contentsOf: f.host), try Data(contentsOf: f.source))
        let competitor = open(f.bridge.path, O_RDONLY | O_DIRECTORY | O_EXLOCK | O_NONBLOCK)
        if competitor >= 0 { close(competitor) }
        XCTAssertLessThan(competitor, 0)
    }

    @MainActor
    func testFirstListenerRecoversTheHostAndReceiptAfterAnUncleanExit() async throws {
        for interrupted in [false, true] {
            let f = try self.fixture()
            try f.prepareUpgrade()
            let replacement = try Data(contentsOf: f.source)
            if interrupted {
                let config = try Data(contentsOf: f.manifest)
                let digest = Data(SHA256.hash(data: replacement + config).map { String(format: "%02x", $0) }.joined().utf8)
                let names = try Registration.rotationNames(for: digest)
                let backup = f.bridge.appendingPathComponent(names.host)
                let receipt = f.bridge.appendingPathComponent(names.receipt)
                try Data(contentsOf: f.host).write(to: backup)
                try digest.write(to: receipt)
                try replacement.write(to: f.host)
                XCTAssertEqual(chmod(backup.path, 0o700), 0)
                XCTAssertEqual(chmod(f.host.path, 0o700), 0)
                XCTAssertEqual(chmod(receipt.path, 0o600), 0)
            }
            let path = f.bridge.appendingPathComponent("events.sock").path
            var address = sockaddr_un()
            let bytes = Array(path.utf8) + [0]
            guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { return XCTFail("Fixture path too long") }
            address.sun_family = sa_family_t(AF_UNIX)
            address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
            withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
            let stale = socket(AF_UNIX, SOCK_STREAM, 0)
            guard stale >= 0 else { return XCTFail("Cannot create fixture socket") }
            let result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(stale, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            close(stale)
            XCTAssertEqual(result, 0)
            XCTAssertEqual(chmod(path, 0o600), 0)
            let transport = MeetingBrowserTransport(directory: f.bridge.path, registration: f.updater)
            transport.start { _, _ in }
            // Both operations run on the same serial socket queue. The pathname
            // exists before start and only disappears for good after stop.
            transport.stop()
            for _ in 0..<150 {
                if !FileManager.default.fileExists(atPath: path),
                   (try? Data(contentsOf: f.host)) == replacement,
                   f.registration.status() == .ready,
                   (try? f.files(f.bridge).count) == 2 { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(try Data(contentsOf: f.host), replacement)
            XCTAssertEqual(f.registration.status(), .ready)
            XCTAssertEqual(try f.files(f.bridge), ["installed.sha256", "pichi-meeting-host"])
        }
    }

    @MainActor
    func testTransportChecksOnceBeforeListeningAndStillStartsWhenTheHelperIsBusy() async throws {
        for busy in [false, true] {
            let f = try self.fixture()
            try f.prepareUpgrade()
            let old = try Data(contentsOf: f.host)
            let next = try Data(contentsOf: f.source)
            let transport = MeetingBrowserTransport(directory: f.bridge.path, registration: f.updater)
            let socket = f.bridge.appendingPathComponent("events.sock")
            func wait(_ expected: Bool) async throws {
                for _ in 0..<100 {
                    if FileManager.default.fileExists(atPath: socket.path) == expected { return }
                    try await Task.sleep(for: .milliseconds(10))
                }
                XCTFail("Listener did not reach expected state")
            }
            let fd = busy ? open(f.host.path, O_RDONLY | O_SHLOCK | O_NONBLOCK) : -1
            if busy, fd < 0 { return XCTFail("Missing fixture lock") }
            transport.start { _, _ in }
            try await wait(true)
            if fd >= 0 { close(fd) }
            XCTAssertEqual(try Data(contentsOf: f.host), busy ? old : next)
            transport.stop()
            try await wait(false)
            transport.start { _, _ in }
            try await wait(true)
            XCTAssertEqual(try Data(contentsOf: f.host), busy ? old : next)
            transport.stop()
            try await wait(false)
        }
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
