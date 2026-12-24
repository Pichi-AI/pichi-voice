import CryptoKit
@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Pichi: a downloaded release is mounted and its app is validated before anything can replace the installation.
/// This runs the real download, the real disk image mount and the real bundle validation against an intercepted
/// release feed. The image holds a synthetic app that no approved developer signed, so validation must refuse it:
/// the update ends as failed, nothing becomes ready to install, and the next check starts clean.
@MainActor
final class UpdateStagedBundleValidationPichiTests: XCTestCase {
    func testAnUnsignedAppInTheDownloadedImageIsRefusedBeforeItCanBeInstalled() async throws {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("UpdateStagedBundleValidationPichiTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let image = try Self.makeDiskImage(in: scratch)
        let imageBytes = try Data(contentsOf: image)

        let token = UUID().uuidString
        let feed = FeedFixture(release: Self.release(digest: "sha256:" + SHA256.hash(data: imageBytes).map { String(format: "%02x", $0) }.joined()),
                               image: imageBytes)
        FeedProtocol.register(feed, token: token)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FeedProtocol.self]
        configuration.httpAdditionalHeaders = [FeedProtocol.tokenHeader: token]
        let session = URLSession(configuration: configuration)
        let suite = "UpdateStagedBundleValidation.\(token)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(false, forKey: SettingsStore.UpdateKeys.showUpdatePopups)
        let presenter = UpdatePromptPresenter()
        let asr = ASRService(meetingModelResidency: MeetingModelResidencyCoordinator())
        let updater = SimpleUpdater(session: session, defaults: defaults, promptPresenter: presenter, installationAdmission: {
            try SimpleUpdater.reserveInstallation(using: asr)
        })
        updater.downloadTemporaryDirectoryForTesting = scratch.appendingPathComponent("downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: try XCTUnwrap(updater.downloadTemporaryDirectoryForTesting), withIntermediateDirectories: true)
        updater.updatesEnabledForTesting = true
        updater.currentVersionForTesting = "0.1.0"
        updater.currentBuildForTesting = "70"
        updater.installStagedForTesting = { _, _ in XCTFail("A refused bundle must never reach installation") }

        updater.checkForUpdatesAutomatically()
        var failure: String?
        for _ in 0..<1500 {
            if case let .failed(message) = updater.downloadState { failure = message; break }
            if case .ready = updater.downloadState { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        defer {
            session.invalidateAndCancel()
            FeedProtocol.remove(token)
            defaults.removePersistentDomain(forName: suite)
            presenter.dismissAll()
            updater.dismissUpdateInstallStatus()
        }
        XCTAssertNotNil(failure, "The unsigned app must fail validation, not become ready: \(updater.downloadState)")
        XCTAssertFalse(failure?.isEmpty ?? true, "The failure says why")
        // Any other failure, such as an image that does not mount, would end the download as failed too.
        XCTAssertEqual(
            failure,
            UpdateBundleValidator.ValidationError.invalidSignature(0).localizedDescription,
            "The mounted app is refused for its signature"
        )
        XCTAssertEqual(feed.downloadCount, 1, "The release was downloaded once")
        XCTAssertFalse(updater.isUpdateInProgress)
        await updater.cancelPendingUpdate()
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: try XCTUnwrap(updater.downloadTemporaryDirectoryForTesting).path)
        XCTAssertTrue(leftovers.allSatisfy { !$0.hasSuffix(".app") }, "No staged app is left behind: \(leftovers)")
    }

    private static func release(digest: String) -> [String: Any] {
        let tag = "v0.1.0+71-public.1"
        let name = "Pichi-Voice.dmg"
        return ["tag_name": tag, "draft": false, "prerelease": false, "assets": [[
            "name": name,
            "content_type": "application/x-apple-diskimage",
            "browser_download_url": "https://github.com/Pichi-AI/pichi-voice/releases/download/\(tag)/\(name)",
            "digest": digest,
        ]]]
    }

    /// A read-only image with one canonical app that carries a minimal Info.plist and no signature.
    private static func makeDiskImage(in scratch: URL) throws -> URL {
        let source = scratch.appendingPathComponent("image-source", isDirectory: true)
        let contents = source.appendingPathComponent("Pichi Voice.app/Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let info: [String: Any] = [
            "CFBundleIdentifier": "ai.pichi.voice.synthetic", "CFBundleName": "Pichi Voice",
            "CFBundleShortVersionString": "0.1.0", "CFBundleVersion": "71", "CFBundlePackageType": "APPL",
        ]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
        let image = scratch.appendingPathComponent("Pichi-Voice.dmg")
        // HFS+ inside UDZO is what a release ships (scripts/dev/package-macos-dmg.py). Writing the file
        // system straight to a file and compressing it takes a third of the time of `hdiutil create`,
        // which attaches a scratch image to copy the folder into.
        let raw = scratch.appendingPathComponent("raw.dmg")
        try Self.hdiutil(["makehybrid", "-quiet", "-hfs", "-default-volume-name", "PichiSynthetic", "-o", raw.path, source.path])
        try Self.hdiutil(["convert", "-quiet", raw.path, "-format", "UDZO", "-o", image.path])
        return image
    }

    private static func hdiutil(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = arguments
        try process.run()
        process.waitUntilExit()
        try XCTSkipUnless(process.terminationStatus == 0, "hdiutil cannot create a disk image here")
    }
}

private final class FeedFixture: @unchecked Sendable {
    private let lock = NSLock()
    private let release: [String: Any]
    private let image: Data
    private var downloads = 0

    init(release: [String: Any], image: Data) {
        self.release = release
        self.image = image
    }

    var downloadCount: Int { self.lock.withLock { self.downloads } }

    func reply(for url: URL) -> Data {
        if url.host == "github.com" {
            self.lock.withLock { self.downloads += 1 }
            return self.image
        }
        return (try? JSONSerialization.data(withJSONObject: [self.release])) ?? Data()
    }
}

private final class FeedProtocol: URLProtocol, @unchecked Sendable {
    static let tokenHeader = "X-Update-Staged-Bundle-Fixture"
    private static let lock = NSLock()
    private nonisolated(unsafe) static var fixtures: [String: FeedFixture] = [:]
    static func register(_ fixture: FeedFixture, token: String) { self.lock.withLock { self.fixtures[token] = fixture } }
    static func remove(_ token: String) { _ = self.lock.withLock { self.fixtures.removeValue(forKey: token) } }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let token = self.request.value(forHTTPHeaderField: Self.tokenHeader),
              let fixture = Self.lock.withLock({ Self.fixtures[token] }), let url = self.request.url,
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)
        else {
            self.client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let data = fixture.reply(for: url)
        self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        self.client?.urlProtocol(self, didLoad: data)
        self.client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
