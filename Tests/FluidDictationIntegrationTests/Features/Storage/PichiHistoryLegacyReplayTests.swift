@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Pichi: history that a person cleared stays cleared, also when an older app version writes the old list into
/// the settings again. Moved from the standalone history probe when the parent folded it into XCTest.
@MainActor
final class PichiHistoryLegacyReplayTests: XCTestCase {
    private static let legacyKey = "TranscriptionHistoryEntries"
    private var root: URL!
    private var defaults: UserDefaults!
    private var suiteName: String!
    private var url: URL!

    override func setUp() async throws {
        try await super.setUp()
        self.root = FileManager.default.temporaryDirectory.appendingPathComponent("pichi-legacy-replay-\(UUID())")
        try FileManager.default.createDirectory(at: self.root, withIntermediateDirectories: true)
        self.suiteName = "PichiHistoryLegacyReplayTests.\(UUID().uuidString)"
        self.defaults = try XCTUnwrap(UserDefaults(suiteName: self.suiteName))
        self.url = self.root.appendingPathComponent("history.sqlite3")
    }

    override func tearDown() async throws {
        self.defaults.removePersistentDomain(forName: self.suiteName)
        try? FileManager.default.removeItem(at: self.root)
        try await super.tearDown()
    }

    private func entry(_ text: String, at seconds: TimeInterval) -> TranscriptionHistoryEntry {
        TranscriptionHistoryEntry(timestamp: Date(timeIntervalSince1970: seconds), rawText: text, processedText: text,
            appName: "Synthetic", windowTitle: "Synthetic", wasAIProcessed: false)
    }

    private func load() async throws -> [TranscriptionHistoryEntry] {
        try await TranscriptionHistoryWriter(defaults: self.defaults, url: self.url).load()
    }

    func testClearedHistoryStaysClearedWhenAnOldListReturns() async throws {
        let old = [self.entry("second", at: 2), self.entry("first", at: 1)]
        try self.defaults.set(JSONEncoder().encode(old), forKey: Self.legacyKey)
        let imported = try await self.load()
        XCTAssertEqual(imported, old)
        XCTAssertNil(self.defaults.data(forKey: Self.legacyKey), "An imported list leaves the settings")

        let store = TranscriptionHistoryStore(writer: TranscriptionHistoryWriter(defaults: self.defaults, url: self.url))
        try await store.waitUntilLoaded()
        store.clearAllHistory()
        await store.finishPendingWrites()

        try self.defaults.set(JSONEncoder().encode(old), forKey: Self.legacyKey)
        let afterSameList = try await self.load()
        XCTAssertTrue(afterSameList.isEmpty, "The same old list must not bring cleared history back")

        let unseen = self.entry("dictated in the older version", at: 3)
        try self.defaults.set(JSONEncoder().encode([unseen] + old), forKey: Self.legacyKey)
        let afterChangedList = try await self.load()
        XCTAssertEqual(afterChangedList, [unseen], "A changed list adds what is new and nothing that was cleared")
    }

    func testOneDeletedEntryStaysDeletedWhenTheOldListReturns() async throws {
        let old = [self.entry("second", at: 2), self.entry("first", at: 1)]
        try self.defaults.set(JSONEncoder().encode(old), forKey: Self.legacyKey)
        let store = TranscriptionHistoryStore(writer: TranscriptionHistoryWriter(defaults: self.defaults, url: self.url))
        try await store.waitUntilLoaded()
        store.deleteEntry(id: old[1].id)
        await store.finishPendingWrites()

        try self.defaults.set(JSONEncoder().encode(old), forKey: Self.legacyKey)
        let afterOldList = try await self.load()
        XCTAssertEqual(afterOldList, [old[0]])
    }
}
