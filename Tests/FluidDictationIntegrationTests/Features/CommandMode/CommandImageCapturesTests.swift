@testable import FluidVoice_Debug
import Darwin
import Foundation
import XCTest

/// Pichi: Command Mode attaches a command's image only from its own capture folder, removes each capture once it
/// has been read or refused, and removes at launch what a quit or crash left in that folder. Every case runs in a
/// private folder in the temporary directory, which is reached through the /var link like the real one.
final class CommandImageCapturesTests: XCTestCase {
    private struct Folders {
        let scratch: URL
        let captures: URL
        let outside: URL
        let outsideImage: URL

        var capturesPath: String { self.captures.standardizedFileURL.path }
    }

    private let bytes = Data("synthetic capture bytes".utf8)

    private func makeFolders() throws -> Folders {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("CommandImageCaptures-\(UUID().uuidString)", isDirectory: true)
        let captures = scratch.appendingPathComponent("captures", isDirectory: true)
        let outside = scratch.appendingPathComponent("outside", isDirectory: true)
        for folder in [captures, outside] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let outsideImage = outside.appendingPathComponent("photo.png")
        try self.bytes.write(to: outsideImage)
        return Folders(scratch: scratch, captures: captures, outside: outside, outsideImage: outsideImage)
    }

    private func capture(_ name: String = "screen.png", chat: String = "chat", in folders: Folders) throws -> URL {
        let directory = folders.captures.appendingPathComponent(chat, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent(name)
        try self.bytes.write(to: file)
        return file
    }

    /// Whether anything, a dangling link included, is at `url`.
    private func exists(_ url: URL) -> Bool {
        var entry = stat()
        return lstat(url.path, &entry) == 0
    }

    private func assertRefusal(_ path: String, in folders: Folders, limit: Int = CommandImageCaptures.maximumBytes,
                               _ expected: CommandImageCaptures.Refusal, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await CommandImageCaptures.take(path: path, folder: folders.captures, limit: limit)
            XCTFail("\(path) must be refused", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? CommandImageCaptures.Refusal, expected, file: file, line: line)
        }
    }

    private func setModified(_ url: URL, to date: Date) throws {
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }

    func testACaptureInsideTheFolderIsReadOnceAndThenRemoved() async throws {
        let folders = try self.makeFolders()
        defer { try? FileManager.default.removeItem(at: folders.scratch) }
        let capture = try self.capture(in: folders)
        XCTAssertTrue(CommandImageCaptures.isInFolder(capture.path, folder: folders.captures))

        let data = try await CommandImageCaptures.take(path: capture.path, folder: folders.captures)
        XCTAssertEqual(data, self.bytes)
        XCTAssertFalse(self.exists(capture), "a capture is removed as soon as it has been read")
        await self.assertRefusal(capture.path, in: folders, .unreadable(path: capture.path))

        // The temporary folder's resolved spelling (/private/var for /var) names the same capture.
        _ = try self.capture(in: folders)
        let resolved = try XCTUnwrap(realpath(capture.path, nil).map { pointer in
            defer { free(pointer) }
            return String(cString: pointer)
        })
        XCTAssertTrue(CommandImageCaptures.isInFolder(resolved, folder: folders.captures))
        let again = try await CommandImageCaptures.take(path: resolved, folder: folders.captures)
        XCTAssertEqual(again, self.bytes)
        XCTAssertFalse(self.exists(capture))
    }

    func testAPathOutsideTheFolderIsRefusedBeforeReading() async throws {
        let folders = try self.makeFolders()
        defer { try? FileManager.default.removeItem(at: folders.scratch) }
        let paths = [
            folders.outsideImage.path,
            folders.captures.path + "/../outside/photo.png",
            folders.captures.path + "-sibling/photo.png",
            folders.captures.path,
            "outside/photo.png",
            "",
        ]
        for path in paths {
            XCTAssertFalse(CommandImageCaptures.isInFolder(path, folder: folders.captures), path)
            await self.assertRefusal(path, in: folders, .outsideFolder(path: path, folder: folders.capturesPath))
            XCTAssertFalse(CommandImageCaptures.remove(path: path, folder: folders.captures), path)
        }
        XCTAssertEqual(try Data(contentsOf: folders.outsideImage), self.bytes, "a file outside the folder is never read or removed")
    }

    func testALinkThatLeadsOutOfTheFolderIsRefused() async throws {
        let folders = try self.makeFolders()
        defer { try? FileManager.default.removeItem(at: folders.scratch) }
        let chat = folders.captures.appendingPathComponent("chat", isDirectory: true)
        try FileManager.default.createDirectory(at: chat, withIntermediateDirectories: true)
        let fileLink = chat.appendingPathComponent("screen.png")
        try FileManager.default.createSymbolicLink(at: fileLink, withDestinationURL: folders.outsideImage)
        let folderLink = folders.captures.appendingPathComponent("linked-chat", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: folderLink, withDestinationURL: folders.outside)

        for path in [fileLink.path, folderLink.appendingPathComponent("photo.png").path] {
            XCTAssertTrue(CommandImageCaptures.isInFolder(path, folder: folders.captures), "the text alone looks inside: \(path)")
            await self.assertRefusal(path, in: folders, .linkOutsideFolder(path: path, folder: folders.capturesPath))
            XCTAssertFalse(CommandImageCaptures.remove(path: path, folder: folders.captures), path)
        }
        XCTAssertTrue(self.exists(fileLink), "removal leaves a link in place")
        XCTAssertEqual(try Data(contentsOf: folders.outsideImage), self.bytes, "the link's target is never read or removed")
    }

    func testOnlyARegularFileIsRead() async throws {
        let folders = try self.makeFolders()
        defer { try? FileManager.default.removeItem(at: folders.scratch) }
        let chat = folders.captures.appendingPathComponent("chat", isDirectory: true)
        try FileManager.default.createDirectory(at: chat, withIntermediateDirectories: true)
        let pipe = chat.appendingPathComponent("screen.png")
        XCTAssertEqual(mkfifo(pipe.path, 0o600), 0)

        // A pipe would block a read; it is refused from its type without being opened.
        await self.assertRefusal(pipe.path, in: folders, .notRegularFile(path: pipe.path))
        await self.assertRefusal(chat.path, in: folders, .notRegularFile(path: chat.path))
        XCTAssertFalse(CommandImageCaptures.remove(path: pipe.path, folder: folders.captures))
        XCTAssertFalse(CommandImageCaptures.remove(path: chat.path, folder: folders.captures))
        XCTAssertTrue(self.exists(pipe))
        XCTAssertTrue(self.exists(chat))
    }

    func testARefusedOrUnusedCaptureIsRemovedByCommandMode() async throws {
        let folders = try self.makeFolders()
        defer { try? FileManager.default.removeItem(at: folders.scratch) }
        let capture = try self.capture(in: folders)

        await self.assertRefusal(capture.path, in: folders, limit: 4, .tooLarge(path: capture.path))
        XCTAssertTrue(self.exists(capture), "a refused read leaves the capture for Command Mode to remove")
        XCTAssertTrue(CommandImageCaptures.remove(path: capture.path, folder: folders.captures))
        XCTAssertFalse(self.exists(capture))
        XCTAssertFalse(CommandImageCaptures.remove(path: capture.path, folder: folders.captures), "nothing is left to remove")

        let missing = folders.captures.appendingPathComponent("chat/missing.png").path
        await self.assertRefusal(missing, in: folders, .unreadable(path: missing))
    }

    func testLeftoversFromBeforeLaunchAreRemovedAndNothingElse() throws {
        let folders = try self.makeFolders()
        defer { try? FileManager.default.removeItem(at: folders.scratch) }
        let launch = Date()
        let before = launch.addingTimeInterval(-3600)
        let after = launch.addingTimeInterval(60)

        let old = try self.capture(chat: "old-chat", in: folders)
        let oldNested = try self.capture("partial.png", chat: "old-chat/nested", in: folders)
        let new = try self.capture(chat: "new-chat", in: folders)
        let emptyOld = folders.captures.appendingPathComponent("empty-old", isDirectory: true)
        try FileManager.default.createDirectory(at: emptyOld, withIntermediateDirectories: true)
        let fileLink = folders.captures.appendingPathComponent("old-link.png")
        try FileManager.default.createSymbolicLink(at: fileLink, withDestinationURL: folders.outsideImage)
        let folderLink = folders.captures.appendingPathComponent("old-folder-link", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: folderLink, withDestinationURL: folders.outside)
        try self.setModified(folders.outsideImage, to: before)
        for url in [old, oldNested, oldNested.deletingLastPathComponent(), old.deletingLastPathComponent(), emptyOld] {
            try self.setModified(url, to: before)
        }
        for url in [new, new.deletingLastPathComponent()] {
            try self.setModified(url, to: after)
        }

        XCTAssertEqual(CommandImageCaptures.removeLeftovers(in: folders.captures, before: launch), 2)
        for url in [old, oldNested, old.deletingLastPathComponent(), emptyOld] {
            XCTAssertFalse(self.exists(url), "left before launch: \(url.lastPathComponent)")
        }
        XCTAssertEqual(try Data(contentsOf: new), self.bytes, "a capture taken after launch stays")
        XCTAssertTrue(self.exists(fileLink), "a link is not a capture")
        XCTAssertTrue(self.exists(folderLink), "a linked folder is neither followed nor removed")
        XCTAssertEqual(try Data(contentsOf: folders.outsideImage), self.bytes, "nothing outside the folder is touched")
        XCTAssertTrue(self.exists(folders.captures), "the folder itself stays")

        // A missing folder, or one that is itself a link, is left alone.
        XCTAssertEqual(CommandImageCaptures.removeLeftovers(in: folders.scratch.appendingPathComponent("missing"), before: launch), 0)
        let rootLink = folders.scratch.appendingPathComponent("captures-link", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: rootLink, withDestinationURL: folders.outside)
        XCTAssertEqual(CommandImageCaptures.removeLeftovers(in: rootLink, before: launch), 0)
        XCTAssertTrue(self.exists(folders.outsideImage))
    }

    /// Launch hands the cleanup to a background task: it finishes while the main actor is still busy.
    @MainActor
    func testLaunchCleanupRunsOffTheMainActor() async throws {
        let folders = try self.makeFolders()
        defer { try? FileManager.default.removeItem(at: folders.scratch) }
        let launch = Date()
        let old = try self.capture(in: folders)
        try self.setModified(old, to: launch.addingTimeInterval(-60))

        let cleanup = CommandImageCaptures.removeLeftoversAfterLaunch(folder: folders.captures, launchedAt: launch)
        let deadline = Date().addingTimeInterval(5)
        while self.exists(old), Date() < deadline {
            usleep(10000)
        }
        XCTAssertFalse(self.exists(old), "the cleanup does not wait for the main actor")
        let removed = await cleanup.value
        XCTAssertEqual(removed, 1)
    }

    /// Every app of a user shares one temporary directory. Each build keeps its captures under its own bundle
    /// identifier, so its folder limit and launch cleanup never reach FluidVoice's or another build's captures.
    @MainActor
    func testEachBuildKeepsItsCapturesInItsOwnFolder() async throws {
        let temporary = FileManager.default.temporaryDirectory
        XCTAssertEqual(CommandScreenshots.root, AppBrand.temporaryDirectory.appendingPathComponent("CommandModeScreenshots", isDirectory: true))
        XCTAssertEqual(AppBrand.temporaryDirectory.lastPathComponent, AppBrand.storageNamespace(for: Bundle.main.bundleIdentifier))
        XCTAssertNotEqual(CommandScreenshots.root.deletingLastPathComponent().standardizedFileURL, temporary.standardizedFileURL,
                          "not the parent's folder, which every build and FluidVoice share")

        let identifiers: [String?] = ["ai.pichi.voice", "ai.pichi.voice.debug", "com.example.other-voice", nil, "../escape", "a/b"]
        let folders = identifiers.map { AppBrand.temporaryDirectory(in: temporary, storageNamespace: AppBrand.storageNamespace(for: $0)) }
        XCTAssertEqual(Set(folders.prefix(4)).count, 4, "two identifiers never share a folder")
        XCTAssertEqual(folders[4], folders[3], "a malformed identifier gets the fixed unbundled folder")
        XCTAssertEqual(folders[5], folders[3])
        for folder in folders {
            XCTAssertEqual(folder.deletingLastPathComponent().standardizedFileURL, temporary.standardizedFileURL, folder.path)
        }

        // One build's launch cleanup leaves a sibling build's captures and the parent's shared folder alone.
        let scratch = temporary.appendingPathComponent("CommandImageCaptures-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let own = AppBrand.temporaryDirectory(in: scratch, storageNamespace: "ai.pichi.voice.debug")
            .appendingPathComponent("CommandModeScreenshots", isDirectory: true)
        let sibling = AppBrand.temporaryDirectory(in: scratch, storageNamespace: "ai.pichi.voice")
            .appendingPathComponent("CommandModeScreenshots", isDirectory: true)
        let shared = scratch.appendingPathComponent("CommandModeScreenshots", isDirectory: true)
        let launch = Date()
        var captures: [URL] = []
        for folder in [own, sibling, shared] {
            let chat = folder.appendingPathComponent("chat", isDirectory: true)
            try FileManager.default.createDirectory(at: chat, withIntermediateDirectories: true)
            let file = chat.appendingPathComponent("screen.png")
            try self.bytes.write(to: file)
            try self.setModified(file, to: launch.addingTimeInterval(-60))
            captures.append(file)
        }
        let removed = await CommandImageCaptures.removeLeftoversAfterLaunch(folder: own, launchedAt: launch).value
        XCTAssertEqual(removed, 1)
        XCTAssertFalse(self.exists(captures[0]), "the build's own leftover goes")
        XCTAssertTrue(self.exists(captures[1]), "another build's capture stays")
        XCTAssertTrue(self.exists(captures[2]), "a capture in the parent's shared folder stays")
    }

    func testRefusalsNameThePathInTheInterfaceLanguage() throws {
        let original = getenv("PICHI_INTERFACE_LANGUAGE").map { String(cString: $0) }
        defer {
            if let original { setenv("PICHI_INTERFACE_LANGUAGE", original, 1) } else { unsetenv("PICHI_INTERFACE_LANGUAGE") }
        }
        let refusals: [CommandImageCaptures.Refusal] = [
            .outsideFolder(path: "/synthetic/photo.png", folder: "/synthetic/captures"),
            .linkOutsideFolder(path: "/synthetic/captures/link.png", folder: "/synthetic/captures"),
            .notRegularFile(path: "/synthetic/captures/pipe"),
            .tooLarge(path: "/synthetic/captures/huge.png"),
            .unreadable(path: "/synthetic/captures/missing.png"),
        ]
        var english: [String] = []
        for language in [PichiInterfaceLanguage.english, .russian] {
            setenv("PICHI_INTERFACE_LANGUAGE", language.rawValue, 1)
            for (index, refusal) in refusals.enumerated() {
                let message = try XCTUnwrap(refusal.errorDescription)
                XCTAssertTrue(message.contains("/synthetic/"), "\(language.rawValue): \(message)")
                XCTAssertFalse(message.contains("%@"), "\(language.rawValue): \(message)")
                if language == .english {
                    XCTAssertTrue(message.hasPrefix("Not attached:"), message)
                    english.append(message)
                } else {
                    XCTAssertTrue(message.hasPrefix("Не прикреплено:"), message)
                    XCTAssertNotEqual(message, english[index])
                }
            }
        }
        let outside = refusals[0].errorDescription ?? ""
        XCTAssertTrue(outside.contains("/synthetic/photo.png") && outside.contains("/synthetic/captures"),
                      "a path outside the folder is told where to save the image instead")
    }
}
