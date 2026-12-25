import Foundation
import XCTest
@testable import PichiVoiceMobile

final class MobileCompiledModelCacheTests: XCTestCase {
    private var caches = FileManager.default.temporaryDirectory

    override func setUpWithError() throws {
        self.caches = FileManager.default.temporaryDirectory.appendingPathComponent("CompiledModels-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: self.caches, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: self.caches) }

    func testANewVersionStartsWithAnEmptyCacheAndKeepsItsOwn() async throws {
        let other = self.caches.appendingPathComponent("downloads/file")
        try self.write(other)
        try self.write(self.model("earlier"))

        let retired = MobileCompiledModelCache.retireEarlierVersions(in: self.caches, version: "1.0 (49)")
        XCTAssertEqual(retired.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: self.model("earlier").path), "Out of the way before a model is opened")
        await MobileCompiledModelCache.remove(retired).value
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.path), "Nothing else in the cache is touched")

        // The same version keeps what the device has prepared since.
        try self.write(self.model("current"))
        XCTAssertEqual(MobileCompiledModelCache.retireEarlierVersions(in: self.caches, version: "1.0 (49)"), [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: self.model("current").path))

        XCTAssertEqual(MobileCompiledModelCache.retireEarlierVersions(in: self.caches, version: "1.0 (50)").count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: self.model("current").path))
    }

    func testARemovalThatWasCutShortIsFinishedLater() async throws {
        try self.write(self.model("earlier"))
        let first = MobileCompiledModelCache.retireEarlierVersions(in: self.caches, version: "1.0 (49)")
        let second = MobileCompiledModelCache.retireEarlierVersions(in: self.caches, version: "1.0 (49)")
        XCTAssertEqual(second.map(\.lastPathComponent), first.map(\.lastPathComponent))
        await MobileCompiledModelCache.remove(second).value
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: self.caches.path), [MobileCompiledModelCache.versionFileName])
    }

    func testAFirstInstallationHasNothingToRemove() {
        let caches = self.caches.appendingPathComponent("not there yet", isDirectory: true)
        XCTAssertEqual(MobileCompiledModelCache.retireEarlierVersions(in: caches, version: "1.0 (49)"), [])
        XCTAssertEqual(MobileCompiledModelCache.retireEarlierVersions(in: caches, version: "1.0 (49)"), [])
    }

    private func model(_ name: String) -> URL {
        self.caches.appendingPathComponent("\(MobileCompiledModelCache.folderName)/21H461/\(name).bundle/model.bin")
    }

    private func write(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("synthetic".utf8).write(to: url)
    }
}
