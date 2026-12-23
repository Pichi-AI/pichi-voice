@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Pichi extensions on the parent's transcript library (#1425): day headers, row times and
/// menu copy follow the interface language, a transcript can be corrected, and speaker names stay inside the private profile.
@MainActor
final class FileTranscriptLibraryTests: XCTestCase {
    func testDayHeadersFollowTheInterfaceLanguage() throws {
        let calendar = Calendar.current
        let today = try XCTUnwrap(calendar.date(bySettingHour: 12, minute: 0, second: 0, of: Date()))
        let yesterday = try XCTUnwrap(calendar.date(byAdding: .day, value: -1, to: today))
        let older = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 3, day: 4, hour: 12)))
        var olderTitles: [String] = []
        for language in [PichiInterfaceLanguage.english, .russian] {
            self.withInterfaceLanguage(language) {
                let titles = [today, yesterday, older].map { FileTranscriptDaySection(date: $0, entries: []).title }
                XCTAssertEqual(titles, [
                    AppLocalization.text("Today", language: language, bundle: .main),
                    AppLocalization.text("Yesterday", language: language, bundle: .main),
                    older.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted).locale(language.locale)),
                ], language.rawValue)
                olderTitles.append(titles[2])
            }
        }
        XCTAssertNotEqual(olderTitles.first, olderTitles.last, "Older days use the interface locale, never the system one")
        self.withInterfaceLanguage(.russian) {
            XCTAssertEqual(FileTranscriptDaySection(date: today, entries: []).title, "Сегодня")
            XCTAssertEqual(FileTranscriptDaySection(date: yesterday, entries: []).title, "Вчера")
        }
    }

    func testRowTimeFollowsTheInterfaceLanguage() throws {
        let date = try XCTUnwrap(Calendar.current.date(from: DateComponents(year: 2026, month: 3, day: 4, hour: 14, minute: 13)))
        var times: [String] = []
        for language in [PichiInterfaceLanguage.english, .russian] {
            self.withInterfaceLanguage(language) {
                let time = FileTranscriptDaySection.time(of: date)
                XCTAssertEqual(time, date.formatted(Date.FormatStyle(date: .omitted, time: .shortened).locale(language.locale)))
                times.append(time)
            }
        }
        XCTAssertNotEqual(times.first, times.last)
        XCTAssertTrue(times.last?.contains("14:13") == true, "Russian rows use the 24-hour clock: \(times)")
    }

    func testExportMenuAndSpeakerSheetCopyHaveRussianText() {
        // Format raw values are catalog keys: the home menu and the transcript menu localize them.
        XCTAssertEqual(
            FileTranscriptionView.ExportFormat.allCases.map { AppLocalization.text($0.rawValue, language: .russian, bundle: .main) },
            ["Текст (.txt)", "JSON (.json)"]
        )
        XCTAssertEqual(AppLocalization.text("Edit speakers", language: .russian, bundle: .main), "Изменить участников")
        XCTAssertEqual(AppLocalization.text("Edit speakers", language: .english, bundle: .main), "Edit speakers")
    }

    func testSpeakerNamesPersistRebuildTranscriptTextAndReachExports() throws {
        let defaults = InMemoryTranscriptHistoryDefaults()
        let store = FileTranscriptionHistoryStore(defaults: defaults)
        store.addEntry(Self.diarizedResult())
        let original = try XCTUnwrap(store.selectedEntry)
        XCTAssertEqual(original.speakerIdentifiers, ["Speaker 1", "Speaker 2"])

        store.renameSpeakers(entryID: original.id, names: ["Speaker 1": "  Алёна  ", "Speaker 2": "Speaker 2", "Speaker 9": "Ghost"])
        let named = try XCTUnwrap(store.selectedEntry)
        XCTAssertEqual(named.speakerNames, ["Speaker 1": "Алёна"])
        XCTAssertEqual(named.speakerDisplayName(for: "Speaker 2"), "Speaker 2")
        XCTAssertEqual(named.speakerSegments, original.speakerSegments, "Diarization labels stay the stable identity")
        XCTAssertEqual(named.text, "[0:00] Алёна: Привет, Ёж!\n\n[0:05] Speaker 2: Second turn")
        XCTAssertEqual(named.fileName, original.fileName)
        XCTAssertEqual(named.searchRevision, 2, "Search reindexes renamed speakers")

        store.renameSpeakers(entryID: original.id, names: ["Speaker 1": "Алёна"])
        XCTAssertEqual(store.selectedEntry, named, "Unchanged names neither save nor reindex")
        XCTAssertEqual(FileTranscriptionHistoryStore(defaults: defaults).entries, [named])

        let text = try XCTUnwrap(TranscriptionDocument(entry: named, format: .text).fileWrapper().regularFileContents)
        XCTAssertEqual(text, named.toTranscriptionResult().textExportData)
        XCTAssertTrue(String(decoding: text, as: UTF8.self).contains("[0:00] Алёна: Привет, Ёж!"))
        let json = try XCTUnwrap(TranscriptionDocument(entry: named, format: .json).fileWrapper().regularFileContents)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: json) as? [String: Any])
        let segments = try XCTUnwrap(object["speakerSegments"] as? [[String: Any]])
        XCTAssertEqual(segments.compactMap { $0["speaker"] as? String }, ["Алёна", "Speaker 2"])

        store.renameSpeakers(entryID: original.id, names: ["Speaker 1": " \n "])
        let cleared = try XCTUnwrap(store.selectedEntry)
        XCTAssertEqual(cleared.speakerNames, [:])
        XCTAssertEqual(cleared.text, original.text, "Clearing a name restores the numbered label")
        XCTAssertEqual(cleared.searchRevision, 3)
    }

    // MARK: - Corrections

    func testACorrectedTranscriptIsSavedSearchedAndExported() throws {
        let defaults = InMemoryTranscriptHistoryDefaults()
        let store = FileTranscriptionHistoryStore(defaults: defaults)
        store.addEntry(TranscriptionResult(text: "Start with queue books today.", confidence: 0.9, duration: 9, processingTime: 1, fileName: "note.wav"))
        let entry = try XCTUnwrap(store.selectedEntry)
        XCTAssertTrue(store.correctText(entryID: entry.id, from: entry.text, to: "Start with QuickBooks today."))
        let corrected = try XCTUnwrap(store.selectedEntry)
        XCTAssertEqual(corrected.text, "Start with QuickBooks today.")
        XCTAssertEqual(corrected.searchRevision, 2, "Search reads the corrected text")
        XCTAssertEqual(corrected.fileName, entry.fileName)
        XCTAssertEqual(FileTranscriptionHistoryStore(defaults: defaults).entries, [corrected], "The correction is stored")
        let text = try XCTUnwrap(TranscriptionDocument(entry: corrected, format: .text).fileWrapper().regularFileContents)
        XCTAssertTrue(String(decoding: text, as: UTF8.self).contains("Start with QuickBooks today."))
    }

    func testACorrectedSpeakersPartKeepsItsTimeNameAndNeighbors() throws {
        let defaults = InMemoryTranscriptHistoryDefaults()
        let store = FileTranscriptionHistoryStore(defaults: defaults)
        store.addEntry(Self.diarizedResult())
        let entry = try XCTUnwrap(store.selectedEntry), part = entry.speakerSegments[0]
        store.renameSpeakers(entryID: entry.id, names: ["Speaker 1": "Алёна"])
        XCTAssertTrue(store.correctText(entryID: entry.id, segmentID: part.id, from: part.text, to: "Здравствуй, Ёж 🦔!"))

        let corrected = try XCTUnwrap(store.selectedEntry)
        XCTAssertEqual(corrected.speakerSegments, [
            SpeakerTranscriptSegment(speaker: "Speaker 1", startSeconds: 0, endSeconds: 4, text: "Здравствуй, Ёж 🦔!"), entry.speakerSegments[1],
        ])
        XCTAssertEqual(corrected.speakerNames, ["Speaker 1": "Алёна"])
        XCTAssertEqual(corrected.text, "[0:00] Алёна: Здравствуй, Ёж 🦔!\n\n[0:05] Speaker 2: Second turn", "Copying, search and exports read this text")
        XCTAssertEqual(FileTranscriptionHistoryStore(defaults: defaults).entries, [corrected])
        let json = try XCTUnwrap(TranscriptionDocument(entry: corrected, format: .json).fileWrapper().regularFileContents)
        XCTAssertTrue(String(decoding: json, as: UTF8.self).contains("Здравствуй, Ёж 🦔!"))
    }

    func testATextThatChangedOrWouldBeEmptyIsNotCorrected() async throws {
        let defaults = InMemoryTranscriptHistoryDefaults()
        let store = FileTranscriptionHistoryStore(defaults: defaults)
        store.addEntry(Self.diarizedResult())
        let entry = try XCTUnwrap(store.selectedEntry), part = entry.speakerSegments[0], other = entry.speakerSegments[1]
        XCTAssertTrue(store.correctText(entryID: entry.id, segmentID: part.id, from: part.text, to: "Здравствуй, Ёж!"))
        let kept = try XCTUnwrap(store.selectedEntry), writes = defaults.writeCount
        let refused: [(entry: UUID, segment: String?, expected: String, corrected: String)] = [
            (entry.id, part.id, part.text, "A draft typed over the text before the last correction"),
            (entry.id, part.id, other.text, "The words of another part"),
            (entry.id, other.id, other.text, " \n "),
            (entry.id, other.id, other.text, other.text),
            (entry.id, "Speaker 9-0.0", other.text, "A part that is gone"),
            (entry.id, nil, kept.text, "The whole text of a transcript with speakers"),
            (UUID(), other.id, other.text, "A transcript that is gone"),
        ]
        for refusal in refused {
            XCTAssertFalse(store.correctText(entryID: refusal.entry, segmentID: refusal.segment, from: refusal.expected, to: refusal.corrected), refusal.corrected)
        }
        XCTAssertEqual(store.selectedEntry, kept)
        XCTAssertEqual(defaults.writeCount, writes)

        try await store.prepareForProfileTransition()
        XCTAssertFalse(store.correctText(entryID: entry.id, segmentID: other.id, from: other.text, to: "Another profile's text"))
        XCTAssertEqual(FileTranscriptionHistoryStore(defaults: defaults).entries, [kept], "A retired store never writes the old profile's history")
    }

    // MARK: - Profiles

    func testConcealedProfileRefusesSpeakerNamesWithoutRewritingHistory() throws {
        try self.withTemporaryGuestProfile { profile in
            let defaults = InMemoryTranscriptHistoryDefaults()
            let store = FileTranscriptionHistoryStore(defaults: defaults, profile: profile)
            store.addEntry(Self.diarizedResult())
            let entry = try XCTUnwrap(store.selectedEntry)
            store.renameSpeakers(entryID: entry.id, names: ["Speaker 1": "Алёна"])
            let named = try XCTUnwrap(store.selectedEntry)
            let writes = defaults.writeCount

            PrivateProfileStorage.conceal(generation: UUID())
            XCTAssertEqual(store.entries, [])
            store.renameSpeakers(entryID: entry.id, names: ["Speaker 1": "Борис", "Speaker 2": "Вера"])
            XCTAssertEqual(defaults.writeCount, writes, "A concealed profile never persists speaker names")

            PrivateProfileStorage.select(profile)
            XCTAssertEqual(store.entries, [named])
            XCTAssertEqual(FileTranscriptionHistoryStore(defaults: defaults, profile: profile).entries, [named])
        }
    }

    func testRetiredStoreRefusesSpeakerNamesAfterProfileTransition() async throws {
        let defaults = InMemoryTranscriptHistoryDefaults()
        let store = FileTranscriptionHistoryStore(defaults: defaults)
        store.addEntry(Self.diarizedResult())
        let entry = try XCTUnwrap(store.selectedEntry)
        let writes = defaults.writeCount

        try await store.prepareForProfileTransition()
        store.renameSpeakers(entryID: entry.id, names: ["Speaker 1": "Алёна"])
        XCTAssertEqual(store.entries, [])
        XCTAssertEqual(defaults.writeCount, writes, "A retired store never writes the old profile's history")
        XCTAssertEqual(FileTranscriptionHistoryStore(defaults: defaults).entries, [entry])
    }

    private static func diarizedResult() -> TranscriptionResult {
        let segments = [
            SpeakerTranscriptSegment(speaker: "Speaker 1", startSeconds: 0, endSeconds: 4, text: "Привет, Ёж!"),
            SpeakerTranscriptSegment(speaker: "Speaker 2", startSeconds: 5, endSeconds: 9, text: "Second turn"),
        ]
        return TranscriptionResult(
            text: segments.map(\.plainText).joined(separator: "\n\n"),
            confidence: 0.9,
            duration: 9,
            processingTime: 1,
            fileName: "interview.wav",
            timestamp: Date(timeIntervalSince1970: 1_700_000_000),
            speakerSegments: segments
        )
    }

    /// The test host reads its interface language from this variable (AppLocalization.language).
    private func withInterfaceLanguage(_ language: PichiInterfaceLanguage, _ body: () throws -> Void) rethrows {
        let original = getenv("PICHI_INTERFACE_LANGUAGE").map { String(cString: $0) }
        defer {
            if let original { setenv("PICHI_INTERFACE_LANGUAGE", original, 1) } else { unsetenv("PICHI_INTERFACE_LANGUAGE") }
        }
        setenv("PICHI_INTERFACE_LANGUAGE", language.rawValue, 1)
        try body()
    }

    /// Concealment changes process-wide profile state; restore the profile and its admission afterwards.
    private func withTemporaryGuestProfile(_ body: (PrivateProfileSnapshot) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FileTranscriptLibraryTests-\(UUID().uuidString)", isDirectory: true)
        let previous = PrivateProfileStorage.current
        let previousAdmitted = PrivateProfileStorage.acceptsNewWork
        defer {
            PrivateProfileStorage.select(previous)
            if !previousAdmitted { PrivateProfileStorage.closeAdmission() }
            try? FileManager.default.removeItem(at: root)
        }
        let profile = try PrivateProfileStorage.proposed(context: nil, generation: UUID(), legacyRootDirectory: root)
        PrivateProfileStorage.select(profile)
        try body(profile)
    }
}

/// History stays in memory, so these tests never touch a real preferences domain.
final class InMemoryTranscriptHistoryDefaults: UserDefaults, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Any] = [:]
    private var writes = 0

    init() { super.init(suiteName: nil)! }

    var writeCount: Int {
        self.lock.withLock { self.writes }
    }

    /// The settings of a profile ask for the plain object. Without this they would read what other runs have left on this Mac.
    override func object(forKey key: String) -> Any? {
        self.lock.withLock { self.values[key] }
    }

    override func data(forKey key: String) -> Data? { self.object(forKey: key) as? Data }

    override func set(_ value: Any?, forKey key: String) {
        self.lock.withLock {
            self.values[key] = value
            self.writes += 1
        }
    }
}
