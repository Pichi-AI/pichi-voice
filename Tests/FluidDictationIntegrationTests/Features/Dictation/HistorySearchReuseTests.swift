import AppKit
@testable import FluidVoice_Debug
import SwiftUI
import XCTest

/// Pichi: one pass over the History page asks the store for the same list many times. The records are
/// scanned once for it, and again only when the records or the question change.
@MainActor
final class HistorySearchReuseTests: XCTestCase {
    private func addNote(_ text: String, to store: TranscriptionHistoryStore) -> UUID {
        let id = UUID()
        store.addEntry(id: id, rawText: text, processedText: text, appName: "Notes", windowTitle: "")
        return id
    }

    func testTheSameQuestionIsAnsweredWithoutAnotherScanUntilTheRecordsChange() async throws {
        let store = TranscriptionHistoryStore.shared
        try await store.waitUntilLoaded()
        let tag = "reuse" + String(UUID().uuidString.prefix(8)).lowercased()
        let first = self.addNote("\(tag) first", to: store)
        var added = [first]
        defer { added.forEach { store.deleteEntry(id: $0) } }

        let before = store.searchScansForTesting
        XCTAssertEqual(store.search(query: tag, pinnedFirst: true).map(\.id), [first])
        XCTAssertEqual(store.search(query: tag, pinnedFirst: true).map(\.id), [first])
        XCTAssertEqual(store.searchScansForTesting - before, 1, "A repeated question does not scan the records again")

        let second = self.addNote("\(tag) second", to: store)
        added.append(second)
        XCTAssertEqual(store.search(query: tag, pinnedFirst: true).map(\.id), [second, first], "A new record is found at once")
        store.toggleStar(id: first)
        XCTAssertEqual(store.search(query: tag, pinnedFirst: true).map(\.id), [first, second], "A pin moves the record at once")
        XCTAssertEqual(store.search(query: tag, starredOnly: true, pinnedFirst: true).map(\.id), [first], "Another filter is another question")
        XCTAssertEqual(store.search(query: tag).map(\.id), [second, first], "Another order is another question")
        store.deleteEntry(id: first)
        XCTAssertEqual(store.search(query: tag).map(\.id), [second], "A deleted record is gone at once")
    }

    func testLiteralSearchMatchesUnicodeLowercasingForEveryLetterAndFallback() {
        let letters = "ABCDEFGHIJKLMNOPQRSTUVWXYZАБВГДЕЁЖЗИЙКЛМНОПРСТУФХЦЧШЩЪЫЬЭЮЯ"
        let fields = letters.map(String.init) + ["Ёлка", "е\u{308}лка", "МАЙ", "маи\u{306}", "A\r\nB", "👩‍💻",
                                                "ΑΒΣ", "Ǎ", "a\u{30c}", "", String(repeating: "К", count: 4097) + "Ё"]
        for key in letters.map(String.init) + ["ЁЛ", "Ел", "АЙ", "аИ", "a\u{30c}", "👩", "βς", "\n", "кё"] {
            let lower = key.lowercased()
            var search = TranscriptionHistoryStore.HistoryLiteralSearch(lowercased: lower)
            for field in fields {
                XCTAssertEqual(search.contains(field), field.lowercased().contains(lower), key)
            }
        }
    }

    func testFinalAndSourceFieldsRemainIndependentWhenTheirByteCountsMatch() {
        var search = TranscriptionHistoryStore.HistoryLiteralSearch(lowercased: "ёж")
        for (raw, final, expected) in [("еж", "ёж", true), ("ёж", "еж", true), ("еж", "еж", false), ("", "", false)] {
            let entry = TranscriptionHistoryEntry(timestamp: Date(), rawText: raw, processedText: final, appName: "",
                                                  windowTitle: "", wasAIProcessed: false)
            XCTAssertEqual(search.matches(entry), expected)
        }
    }

    func testExtendingAndReplacingAQueryPreservesEveryFieldAndPinOrder() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let defaults = try XCTUnwrap(CorrectionMemoryDefaults(suiteName: nil))
        let writer = TranscriptionHistoryWriter(defaults: defaults, url: directory.appendingPathComponent("test.sqlite"))
        let store = TranscriptionHistoryStore(writer: writer, audioStore: DictationAudioHistoryStore(rootDirectory: directory))
        try await store.waitUntilLoaded()
        let a = self.addNote("Кварц", to: store)
        store.toggleStar(id: a)
        let b = UUID()
        store.addEntry(id: b, rawText: "квартира", processedText: "Office", appName: "Редактор", windowTitle: "Résumé")
        let c = self.addNote("Квас", to: store)
        XCTAssertEqual(store.search(query: "к", pinnedFirst: true).map(\.id), [a, c, b])
        XCTAssertEqual(store.search(query: "КВАР", pinnedFirst: true).map(\.id), [a, b])
        XCTAssertEqual(store.search(query: "кварц", pinnedFirst: true).map(\.id), [a])
        XCTAssertEqual(store.search(query: "ква", pinnedFirst: true).map(\.id), [a, c, b])
        XCTAssertEqual(store.search(query: "квар").map(\.id), [b, a])
        XCTAssertEqual(store.search(query: "квар", starredOnly: true).map(\.id), [a])
        XCTAssertEqual(store.search(query: "кварт").map(\.id), [b])
        for key in ["off", "office", "ред", "реда", "RÉ", "Re\u{301}sumé"] {
            XCTAssertEqual(store.search(query: key).map(\.id), [b], key)
        }
        XCTAssertTrue(store.search(query: "missing").isEmpty)
        let added = self.addNote("missing word", to: store)
        XCTAssertEqual(store.search(query: "missing w").map(\.id), [added])
        await store.finishPendingWrites()
        store.concealPrivateProjections()
        XCTAssertTrue(store.search(query: "missing wo").isEmpty)
    }

    func testOpeningAndRedrawingThePageScansTheRecordsOnce() async throws {
        let store = TranscriptionHistoryStore.shared
        try await store.waitUntilLoaded()
        let previousSelection = store.selectedEntryID
        let ids = (0..<3).map { self.addNote("open page note \($0)", to: store) }
        defer {
            ids.forEach { store.deleteEntry(id: $0) }
            store.selectedEntryID = previousSelection
        }
        await store.finishPendingWrites()

        let before = store.searchScansForTesting
        let size = NSSize(width: 900, height: 640)
        let host = NSHostingView(rootView: TranscriptionHistoryView().frame(width: size.width, height: size.height).appTheme(.dark))
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -10_000, y: -10_000), size: size),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer {
            window.contentView = nil
            window.close()
        }
        func draw() async throws {
            for _ in 0..<10 {
                host.layoutSubtreeIfNeeded()
                host.displayIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        try await draw()
        XCTAssertEqual(store.searchScansForTesting - before, 1, "Opening the page scans the records once")

        // Returning to the app redraws the page to recheck saved audio, with the same records.
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        try await draw()
        XCTAssertEqual(store.searchScansForTesting - before, 1, "A redraw with the same records scans nothing")
    }
}
