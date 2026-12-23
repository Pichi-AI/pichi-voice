import CryptoKit
@testable import FluidVoice_Debug
import Foundation
import PichiTextPrivacy
import XCTest

/// Where the app keeps model files the user's disk may hold links and another letter case above the
/// app's own folder; a link below that folder may point at files that are not the app's.
final class PichiModelFolderLinkTests: XCTestCase {
    private var base = URL(fileURLWithPath: "/")
    private let bytes = Data("Synthetic model payload behind a linked folder.".utf8)

    override func setUpWithError() throws {
        self.base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("ModelFolderLinks-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: self.base, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: self.base)
    }

    func testS1MiniInstallsWhenTheHomeFolderIsALink() async throws {
        try self.makeFolder("OtherDisk/Anna/Library/Application Support/app")
        try self.makeLink("Anna", to: "OtherDisk/Anna")
        try await self.assertInstallsAndCanBeDeleted(appFolder: "Anna/Library/Application Support/app")
    }

    func testS1MiniInstallsWhenApplicationSupportIsALink() async throws {
        try self.makeFolder("OtherDisk/Support")
        try self.makeFolder("Anna/Library")
        try self.makeLink("Anna/Library/Application Support", to: "OtherDisk/Support")
        try await self.assertInstallsAndCanBeDeleted(appFolder: "Anna/Library/Application Support/app")
    }

    func testS1MiniInstallsWhenTheAppFolderIsALink() async throws {
        try self.makeFolder("OtherDisk/app")
        try self.makeFolder("Anna/Library/Application Support")
        try self.makeLink("Anna/Library/Application Support/app", to: "OtherDisk/app")
        try await self.assertInstallsAndCanBeDeleted(appFolder: "Anna/Library/Application Support/app")
    }

    func testS1MiniInstallsWhenTheHomeFolderIsWrittenWithAnotherLetterCase() async throws {
        try self.makeFolder("Anna/Library/Application Support/app")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: self.url("anna").path), "The volume is case sensitive")
        try await self.assertInstallsAndCanBeDeleted(appFolder: "anna/Library/Application Support/app")
    }

    /// A developer's override folder is outside the app folder: links above it are still the disk's.
    func testS1MiniInstallsThroughALinkAboveAFolderOutsideTheAppFolder() async throws {
        try self.makeFolder("OtherDisk/Models")
        try self.makeLink("Models", to: "OtherDisk/Models")
        let store = self.store(at: self.url("Models/own"), appFolder: self.url("app"))
        _ = try await store.prepare(progressHandler: nil)
        XCTAssertTrue(store.isInstalled())
        XCTAssertEqual(store.removableURLs.count, 2)
    }

    func testS1MiniNeitherWritesNorListsThroughALinkInsideTheAppFolder() async throws {
        let appFolder = self.url("app")
        let version = try XCTUnwrap(S1MiniProviderFeature.modelDescriptor.artifact.version)
        let modelID = S1MiniProviderFeature.modelDescriptor.id
        // The link stands at the app folder's own entry, at the store root, at the model and at its version.
        for (index, linked) in ["s1", "s1/Models", "s1/Models/\(modelID)", "s1/Models/\(modelID)/\(version)"].enumerated() {
            let foreign = self.url("foreign-\(index)")
            try FileManager.default.createDirectory(at: foreign, withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: appFolder)
            let link = appFolder.appendingPathComponent(linked)
            try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: foreign)
            let store = self.store(at: appFolder.appendingPathComponent("s1/Models"), appFolder: appFolder)

            do {
                _ = try await store.prepare(progressHandler: nil)
                XCTFail("\(linked): a linked folder must not be written")
            } catch let error as PichiModelFolderLink {
                XCTAssertEqual(error.link.path, link.path, linked)
                XCTAssertTrue(error.localizedDescription.contains(link.path), "The message names what to remove")
            }
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: foreign.path), [], linked)

            // Someone else's files at the places the store would delete from stay out of the removal list.
            try FileManager.default.createDirectory(at: store.modelURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try self.bytes.write(to: store.modelURL)
            try Data("{}".utf8).write(to: store.receiptURL)
            XCTAssertEqual(store.removableURLs, [], linked)
        }
    }

    func testAFileThatIsALinkIsNotRemovable() async throws {
        let appFolder = self.url("app")
        let store = self.store(at: appFolder.appendingPathComponent("s1/Models"), appFolder: appFolder)
        _ = try await store.prepare(progressHandler: nil)
        let foreign = self.url("foreign-receipt")
        try Data("{}".utf8).write(to: foreign)
        try FileManager.default.removeItem(at: store.receiptURL)
        try FileManager.default.createSymbolicLink(at: store.receiptURL, withDestinationURL: foreign)

        XCTAssertEqual(store.removableURLs, [])
    }

    func testPrivacyModelIsDeletedThroughALinkAboveItsFolderButNotThroughALinkedModel() async throws {
        try self.makeFolder("OtherDisk/app/TextPrivacy")
        try self.makeLink("app", to: "OtherDisk/app")
        let store = PichiTranscriptPrivacyModelStore(directory: self.url("app/TextPrivacy"), appFolder: self.url("app"))
        let model = await store.directory
        try FileManager.default.createDirectory(at: model, withIntermediateDirectories: true)
        try await store.deleteInstalledModel()
        XCTAssertFalse(FileManager.default.fileExists(atPath: model.path))

        try self.makeFolder("foreign")
        try FileManager.default.createSymbolicLink(at: model, withDestinationURL: self.url("foreign"))
        do {
            try await store.deleteInstalledModel()
            XCTFail("A linked model folder is not the app's")
        } catch let error as PichiModelFolderLink {
            XCTAssertEqual(error.link.lastPathComponent, model.lastPathComponent)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: self.url("foreign").path))
    }

    func testPrivacyModelContentIsCheckedThroughALinkAboveItsFolderButNotThroughALinkedFolder() throws {
        try self.makeFolder("OtherDisk/TextPrivacy/model")
        try self.makeLink("TextPrivacy", to: "OtherDisk/TextPrivacy")
        let descriptor = PIIModelDescriptor.russianA1
        let artifact = descriptor.artifacts[0].filename
        let model = self.url("TextPrivacy/model")
        try Data("short".utf8).write(to: model.appendingPathComponent(artifact))
        // The folder is accepted, so the check reaches the files and finds this one wrong.
        XCTAssertThrowsError(try descriptor.verify(in: model)) {
            XCTAssertEqual($0 as? TextPrivacyError, .checksumMismatch(artifact))
        }
        try self.makeLink("alias", to: "OtherDisk/TextPrivacy/model")
        XCTAssertThrowsError(try descriptor.verify(in: self.url("alias"))) {
            XCTAssertEqual($0 as? TextPrivacyError, .incompatibleModel)
        }
    }

    private func assertInstallsAndCanBeDeleted(appFolder: String, file: StaticString = #filePath, line: UInt = #line) async throws {
        let app = self.url(appFolder)
        let store = self.store(at: app.appendingPathComponent("s1/Models"), appFolder: app)
        _ = try await store.prepare(progressHandler: nil)
        XCTAssertTrue(store.isInstalled(), file: file, line: line)
        XCTAssertEqual(Set(store.removableURLs), Set([store.modelURL, store.receiptURL]), file: file, line: line)
        // The removal service takes only files whose resolved path is inside the resolved model folder.
        let root = store.directoryURL.resolvingSymlinksInPath().standardizedFileURL.path + "/"
        for url in store.removableURLs {
            XCTAssertTrue(url.resolvingSymlinksInPath().standardizedFileURL.path.hasPrefix(root), file: file, line: line)
        }
    }

    private func store(at directory: URL, appFolder: URL) -> S1MiniModelStore {
        var model = S1MiniProviderFeature.modelDescriptor
        model.artifact.byteCount = Int64(self.bytes.count)
        model.artifact.sha256 = SHA256.hash(data: self.bytes).map { String(format: "%02x", $0) }.joined()
        let bytes = self.bytes, temporary = self.base
        return S1MiniModelStore(directoryURL: directory, model: model, download: { url, _, progress in
            let file = temporary.appendingPathComponent("download-" + UUID().uuidString)
            try bytes.write(to: file)
            progress(Int64(bytes.count), Int64(bytes.count))
            return (file, HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!)
        }, appFolder: appFolder)
    }

    private func url(_ path: String) -> URL { self.base.appendingPathComponent(path, isDirectory: true) }

    private func makeFolder(_ path: String) throws {
        try FileManager.default.createDirectory(at: self.url(path), withIntermediateDirectories: true)
    }

    private func makeLink(_ path: String, to destination: String) throws {
        try FileManager.default.createSymbolicLink(at: self.base.appendingPathComponent(path), withDestinationURL: self.url(destination))
    }
}
