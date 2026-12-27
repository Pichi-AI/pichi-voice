@testable import FluidVoice_Debug
import AppKit
import SwiftUI
import XCTest

/// Pichi: the dictionary list looks as the parent's, one line per word. A word's voice actions are in its context menu.
@MainActor
final class PichiDictionaryHomeRowTests: XCTestCase {
    private final class Recorder {
        var recorded: [UUID] = []
        var opened: [UUID] = []
    }

    override func setUp() async throws {
        try await super.setUp()
        // Compare the rows, excluding the random particles behind each page.
        let settings = SettingsStore.shared
        let seasonal = settings.seasonalThemeEnabled
        settings.seasonalThemeEnabled = false
        self.addTeardownBlock { @MainActor in settings.seasonalThemeEnabled = seasonal }
    }

    private static let learned = SettingsStore.CustomDictionaryEntry(triggers: ["пичи вой", "pitchy voice"], replacement: "Pichi Voice")
    private static let plain = SettingsStore.CustomDictionaryEntry(triggers: [], replacement: "Ёжик")
    private static let long = SettingsStore.CustomDictionaryEntry(triggers: ["гит хаб", "гитхаб", "джит хаб"], replacement: "GitHub")

    private func actions(_ recorder: Recorder, canRecord: Bool = true) -> PichiDictionaryRowActions {
        let learnedID = Self.learned.id
        return PichiDictionaryRowActions(
            audioSummary: { entry in
                entry.id == learnedID ? DictionarySavedAudioSummary(count: 2, heardVariants: ["пичи войс"]) : nil
            },
            canRecordPronunciation: canRecord,
            recordPronunciation: { recorder.recorded.append($0.id) },
            openRecordings: { recorder.opened.append($0.id) }
        )
    }

    /// The page in a window of its own, with or without the Pichi actions.
    private func window(_ pichi: PichiDictionaryRowActions?, theme: AppTheme = .light, appearance: NSAppearance.Name = .aqua,
                        entries: [SettingsStore.CustomDictionaryEntry] = [learned, plain, long]) -> NSWindow {
        let list = DictionaryHomeList(
            entries: entries, notice: nil,
            actions: DictionaryHomeActions(addWord: {}, edit: { _ in }, delete: { _ in }, importDictionary: {}, exportDictionary: {},
                                           openCustomWords: {}, pichi: pichi),
            isCustomWordsPresented: .constant(false)
        ) { EmptyView() }
        let size = NSSize(width: 760, height: 900)
        let host = NSHostingView(rootView: list.frame(width: size.width, height: size.height)
            .background(theme.palette.contentBackground).appTheme(theme))
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -10_000, y: -10_000), size: size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        // As in the app: the system's text colors follow the window, so a dark page in a light one has black text on black.
        window.appearance = NSAppearance(named: appearance)
        window.contentView = host
        window.orderFrontRegardless()
        return window
    }

    /// The pixel lines of the page from top to bottom.
    private func lines(_ window: NSWindow) throws -> [Data] {
        let host = try XCTUnwrap(window.contentView)
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: image)
        let pixels = try XCTUnwrap(image.bitmapData)
        return (0..<image.pixelsHigh).map { Data(bytes: pixels + $0 * image.bytesPerRow, count: image.bytesPerRow) }
    }

    /// The lines of pages that are open together, taken in one turn after they have settled.
    private func lines(_ windows: [NSWindow]) async throws -> [[Data]] {
        defer { windows.forEach { $0.contentView = nil; $0.close() } }
        let deadline = Date().addingTimeInterval(0.6)
        while Date() < deadline {
            for window in windows { _ = try self.lines(window) }
            try await Task.sleep(for: .milliseconds(20))
        }
        return try windows.map { try self.lines($0) }
    }

    private func withLanguage(_ language: PichiInterfaceLanguage, _ body: () async throws -> Void) async rethrows {
        let original = getenv("PICHI_INTERFACE_LANGUAGE").map { String(cString: $0) }
        defer {
            if let original { setenv("PICHI_INTERFACE_LANGUAGE", original, 1) } else { unsetenv("PICHI_INTERFACE_LANGUAGE") }
        }
        setenv("PICHI_INTERFACE_LANGUAGE", language.rawValue, 1)
        try await body()
    }

    /// Everything down to the last word is drawn exactly as in the parent's list: the Pichi actions add nothing to a
    /// row, and the note about hidden words stands below the words instead of pushing them down.
    func testWordsAreDrawnAsInTheParentsListAndTheNoteStandsBelowThem() async throws {
        for (name, theme, appearance) in [("light", AppTheme.light, NSAppearance.Name.aqua), ("dark", .dark, .darkAqua)] {
            // How a page is drawn also depends on the app: whether it is active, light or dark. That can change between two
            // pictures, so both pages are open together and their pictures are taken in one turn.
            let pages = try await self.lines([
                self.window(nil, theme: theme, appearance: appearance),
                self.window(self.actions(Recorder()), theme: theme, appearance: appearance),
            ])
            let parent = pages[0], pichi = pages[1]
            XCTAssertEqual(parent.count, pichi.count)
            let empty = try XCTUnwrap(parent.last)
            let lastWord = try XCTUnwrap(parent.lastIndex { $0 != empty }, "The list draws its words")
            let difference = parent.indices.first { parent[$0] != pichi[$0] }
            XCTAssertEqual(difference.map { $0 > lastWord }, true,
                           "The first difference from the parent's list is below the last word: \(name), line "
                               + "\(difference ?? -1) of \(parent.count), last word in line \(lastWord)")
            XCTAssertGreaterThan(try XCTUnwrap(pichi.lastIndex { $0 != empty }), lastWord, "The note is still there")
        }
    }

    /// A word with one heard spelling skips the choice between two layouts, and its spelling still stands on the row.
    func testTheOnlySpellingOfAWordStandsOnItsRow() async throws {
        func word(_ spellings: [String]) -> [SettingsStore.CustomDictionaryEntry] { [.init(triggers: spellings, replacement: "GitHub")] }
        let pages = try await self.lines([["гитхаб"], ["гитхаб"], ["джитхаб"], []].map { self.window(nil, entries: word($0)) })
        let (one, again, another, voiceOnly) = (pages[0], pages[1], pages[2], pages[3])
        XCTAssertEqual(one, again)
        XCTAssertNotEqual(one, another, "The row shows what was heard")
        XCTAssertNotEqual(one, voiceOnly)
    }

    func testSummariesKeepModelOrderAndExcludeStaleLabelsAndOtherEntries() {
        func profile(_ id: UUID, _ label: String, _ model: String, _ heard: String) -> PronunciationDictionaryProfile {
            let capture = PronunciationEnrollmentCapture(
                values: [1],
                sourceFrameCount: 1,
                modelKey: model,
                originalAudioID: UUID(),
                observedText: heard
            )
            return .init(dictionaryEntryID: id, label: label, modelKey: model, hiddenSize: 1, enrollments: [capture])
        }
        let word = Self.learned, other = Self.plain
        let profiles = [
            profile(word.id, word.replacement.lowercased(), "first", "voice"),
            profile(word.id, "Earlier name", "second", "stale"),
            profile(UUID(), word.replacement, "first", "unrelated"),
            profile(word.id, word.replacement, "third", "vois")
        ]
        let summaries = DictionarySavedAudioSummary.byEntry([word, other], profiles: profiles)
        XCTAssertEqual(summaries.count, 1)
        XCTAssertEqual(summaries[word.id]?.count, 2)
        XCTAssertEqual(summaries[word.id]?.heardVariants, ["voice", "vois"])
        XCTAssertNil(summaries[other.id])
        XCTAssertTrue(DictionarySavedAudioSummary.byEntry([word], profiles: []).isEmpty)
        XCTAssertTrue(DictionarySavedAudioSummary.byEntry([other], profiles: [profile(other.id, "Old", "test", "stale")]).isEmpty)
    }

    func testAudioSummaryExcludesFeatureOnlyReferences() {
        let legacy = PronunciationEnrollmentCapture(values: [1], sourceFrameCount: 1, modelKey: "fixture")
        var inspection = legacy
        inspection.inspectionID = UUID()
        var original = legacy
        original.originalAudioID = UUID()
        XCTAssertEqual(DictionarySavedAudioSummary.from([legacy, inspection, original]).count, 2)
        XCTAssertEqual(DictionarySavedAudioSummary.from([legacy]).count, 0)
    }

    func testContextMenuOffersSavedRecordingsOnlyWhenTheWordHasThem() async throws {
        let recorder = Recorder()
        let actions = self.actions(recorder, canRecord: false)
        let commands = actions.commands(for: Self.learned)
        XCTAssertEqual(commands.map(\.id), ["record", "recordings"])
        XCTAssertEqual(commands.map(\.isEnabled), [false, true], "Recording waits for pronunciation matching and an idle microphone")
        XCTAssertEqual(actions.commands(for: Self.plain).map(\.id), ["record"])
        XCTAssertEqual(self.actions(recorder).commands(for: Self.plain).map(\.isEnabled), [true])
        commands.forEach { $0.perform() }
        XCTAssertEqual(recorder.recorded, [Self.learned.id])
        XCTAssertEqual(recorder.opened, [Self.learned.id])
        try await self.withLanguage(.russian) {
            let titles = actions.commands(for: Self.learned).map(\.title)
            XCTAssertEqual(titles, ["Record pronunciation", "Saved recordings"].map {
                AppLocalization.text($0, language: .russian, bundle: .main)
            })
            XCTAssertFalse(titles.contains("Record pronunciation"), "Menu titles follow the interface language")
        }
    }
}
