@testable import FluidVoice_Debug
import AppKit
import Foundation
import XCTest

/// Pichi: Command Mode's consent to send screenshots and images. Like the screen consents of Dictation and Edit
/// Mode it lives in the profile's defaults, starts unanswered and stays out of settings backups. Every profile
/// here is synthetic and removed afterwards, and captures go to a folder of their own inside the capture folder.
@MainActor
final class CommandImageSharingConsentTests: XCTestCase {
    func testTheAnswerStartsUnaskedAndBelongsToItsProfile() async throws {
        try await self.withProfiles { a, b in
            let settings = SettingsStore(defaults: PrivateProfileDefaults(), initializeDesktop: false)
            PrivateProfileStorage.select(a)
            XCTAssertNil(settings.commandModeImageSharing, "a new profile has not been asked")
            settings.commandModeImageSharing = true
            XCTAssertEqual(SettingsStore.shared.commandModeImageSharing, true, "every store of the profile sees its answer")
            PrivateProfileStorage.select(b)
            XCTAssertNil(settings.commandModeImageSharing, "another profile is asked on its own")
            settings.commandModeImageSharing = false
            XCTAssertEqual(SettingsStore.shared.commandModeImageSharing, false)
            PrivateProfileStorage.select(a)
            XCTAssertEqual(settings.commandModeImageSharing, true, "each profile keeps its own answer")
            settings.commandModeImageSharing = nil
            XCTAssertNil(settings.commandModeImageSharing, "a cleared answer is asked for again")
        }
    }

    func testTheAnswerIsLeftOutOfSettingsBackups() throws {
        let name = "CommandImageSharingConsent-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let settings = SettingsStore(defaults: defaults, initializeDesktop: false)
        settings.commandModeImageSharing = true
        let payload = settings.makeBackupPayload()
        let encoded = try JSONEncoder().encode(payload)
        let values = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertNil(values["commandModeImageSharing"])
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains(SettingsStore.Keys.commandModeImageSharing))
        settings.commandModeImageSharing = false
        settings.restore(from: payload)
        XCTAssertEqual(settings.commandModeImageSharing, false, "restoring a backup does not bring an earlier consent back")
    }

    func testAttachingAnImageAsksUntilTheProfileAllowed() async throws {
        let name = "CommandImageSharingConsent-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let settings = SettingsStore(defaults: defaults, initializeDesktop: false)
        var questions = 0

        var allowed = await CommandImageSharingPrompt.allowsSending(settings: settings) { questions += 1; return false }
        XCTAssertFalse(allowed, "a cancelled question attaches nothing")
        XCTAssertNil(settings.commandModeImageSharing, "cancelling is not an answer")
        XCTAssertEqual(questions, 1)

        settings.commandModeImageSharing = false
        allowed = await CommandImageSharingPrompt.allowsSending(settings: settings) { questions += 1; return true }
        XCTAssertTrue(allowed, "attaching an image asks again after a decline, and allowing it is the consent")
        XCTAssertEqual(settings.commandModeImageSharing, true)
        XCTAssertEqual(questions, 2)

        allowed = await CommandImageSharingPrompt.allowsSending(settings: settings) { questions += 1; return false }
        XCTAssertTrue(allowed, "once allowed, images are attached without asking")
        XCTAssertEqual(questions, 2)
    }

    func testOnlyACaptureFromTheFolderWaitsForTheAnswer() async throws {
        try await self.withProfiles { a, _ in
            PrivateProfileStorage.select(a)
            let service = CommandModeService()
            let capture = CommandScreenshots.root.appendingPathComponent("synthetic-chat/screen.png").path
            XCTAssertTrue(service.awaitsImageConsent(for: capture))
            for path in [nil, "", "screen.png", "/synthetic/elsewhere/screen.png", CommandScreenshots.root.path + "-sibling/screen.png"] {
                XCTAssertFalse(service.awaitsImageConsent(for: path), "\(path ?? "nil") is no capture, so nothing is asked")
            }
            SettingsStore.shared.commandModeImageSharing = false
            XCTAssertFalse(service.awaitsImageConsent(for: capture), "a declined profile is not asked again")
            SettingsStore.shared.commandModeImageSharing = true
            XCTAssertFalse(service.awaitsImageConsent(for: capture))
        }
    }

    func testACaptureIsSentOnlyWithConsentAndRemovedEitherWay() async throws {
        try await self.withProfiles { a, _ in
            PrivateProfileStorage.select(a)
            let service = CommandModeService()
            let manager = FileManager.default
            let folder = CommandScreenshots.root.appendingPathComponent("CommandImageSharingConsent-\(UUID().uuidString)", isDirectory: true)
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? manager.removeItem(at: folder) }
            let capture = folder.appendingPathComponent("screen.png")
            let png = try Self.syntheticPNG()

            for answer: Bool? in [nil, false] {
                SettingsStore.shared.commandModeImageSharing = answer
                try png.write(to: capture)
                do {
                    _ = try await service.loadCommandImage(path: capture.path)
                    XCTFail("A capture must not be read without consent")
                } catch {
                    XCTAssertEqual(error as? CommandImageCaptures.Refusal, .sharingOff)
                }
                XCTAssertTrue(manager.fileExists(atPath: capture.path), "a refused capture is not read")
                service.discardCommandImage(at: capture.path)
                XCTAssertFalse(manager.fileExists(atPath: capture.path), "the command removes it unsent")
            }

            SettingsStore.shared.commandModeImageSharing = true
            try png.write(to: capture)
            let image = try await service.loadCommandImage(path: capture.path)
            XCTAssertEqual([image.width, image.height], [4, 3])
            XCTAssertFalse(manager.fileExists(atPath: capture.path), "a capture is removed once it has been read")

            // A path outside the folder is refused as such, whatever the answer, and the file stays.
            let outside = manager.temporaryDirectory.appendingPathComponent("CommandImageSharingConsent-\(UUID().uuidString).png")
            try png.write(to: outside)
            defer { try? manager.removeItem(at: outside) }
            for answer: Bool? in [nil, false, true] {
                SettingsStore.shared.commandModeImageSharing = answer
                do {
                    _ = try await service.loadCommandImage(path: outside.path)
                    XCTFail("A path outside the capture folder must be refused")
                } catch {
                    let refusal = error as? CommandImageCaptures.Refusal
                    let expected = CommandImageCaptures.Refusal.outsideFolder(
                        path: outside.path, folder: CommandScreenshots.root.standardizedFileURL.path
                    )
                    XCTAssertEqual(refusal, expected, "answer \(answer.map(String.init) ?? "nil")")
                }
                service.discardCommandImage(at: outside.path)
                XCTAssertTrue(manager.fileExists(atPath: outside.path), "a file outside the folder is never removed")
            }
        }
    }

    // MARK: - Support

    /// Two synthetic account profiles. The original profile is selected again and their defaults are removed.
    private func withProfiles(_ body: (PrivateProfileSnapshot, PrivateProfileSnapshot) async throws -> Void) async throws {
        let original = PrivateProfileStorage.current
        let id = UUID().uuidString
        let identity = AccountIdentity(issuer: "https://synthetic.invalid/command-images", subject: id, internalUserID: id)
        let a = try PrivateProfileStorage.proposed(
            context: AccountContext(identity: identity, organizationID: "synthetic-org", workspaceID: "A", generation: UUID()),
            generation: UUID()
        )
        let b = try PrivateProfileStorage.proposed(
            context: AccountContext(identity: identity, organizationID: "synthetic-org", workspaceID: "B", generation: UUID()),
            generation: UUID()
        )
        defer {
            PrivateProfileStorage.select(original)
            for profile in [a, b] {
                UserDefaults.standard.removePersistentDomain(forName: AppBrand.storageNamespace + ".private-profile." + profile.id)
            }
        }
        try await body(a, b)
    }

    static func syntheticPNG() throws -> Data {
        let image = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 3, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        return try XCTUnwrap(image.representation(using: .png, properties: [:]))
    }
}
