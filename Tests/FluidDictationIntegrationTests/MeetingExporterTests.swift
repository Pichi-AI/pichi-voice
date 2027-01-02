@testable import FluidVoice_Debug
import Foundation
import XCTest

@MainActor
final class MeetingExporterTests: XCTestCase {
    private var root: URL!
    private var vault: URL!
    private var store: MeetingSessionStore!
    private var preferences = MeetingExportPreferences()
    private var exporter: MeetingExporter!

    override func setUp() async throws {
        self.root = FileManager.default.temporaryDirectory.appendingPathComponent("Export-\(UUID().uuidString)", isDirectory: true)
        self.vault = self.root.appendingPathComponent("Vault", isDirectory: true)
        try FileManager.default.createDirectory(at: self.vault, withIntermediateDirectories: true)
        self.store = MeetingSessionStore(rootDirectory: self.root.appendingPathComponent("Meetings", isDirectory: true))
        self.preferences = .init(enabledItems: Set(MeetingExportItem.allCases), target: self.vault.path)
        self.exporter = MeetingExporter(store: self.store, destinations: [self.obsidian])
    }

    override func tearDown() async throws {
        self.exporter = nil
        try? FileManager.default.removeItem(at: self.root)
    }

    func testAMeetingIsOneNoteNamedAfterItWithOrderedSections() async throws {
        let meeting = try await self.saveMeeting(title: "Roadmap review", notes: "- [ ] send deck")
        // A summary that lands first must still end up below the transcript and notes.
        try await self.complete(meeting)
        try await self.summarize("Agreed to ship", meeting)
        XCTAssertEqual(try self.noteNames(), ["[FluidMeet] Roadmap review.md"])
        let text = try self.text()
        let positions = try ["## Transcript", "Ship Friday", "## Notes", "- [ ] send deck", "## Summary", "Agreed to ship"].map {
            try XCTUnwrap(text.range(of: $0)?.lowerBound, $0)
        }
        XCTAssertEqual(positions, positions.sorted())
    }

    func testEditsAndRegeneratedSummariesUpdateTheSameNote() async throws {
        var meeting = try await self.saveMeeting(notes: "First")
        await self.finish(meeting)
        try await self.summarize("One", meeting)
        try await self.summarize("Two", meeting)
        try await self.summarize("Owner: Maya", meeting, kind: .actions)
        meeting.notes = "Second"
        try await self.edit(meeting)

        XCTAssertEqual(try self.noteNames().count, 1)
        let text = try self.text()
        for expected in ["Second", "Two", "Owner: Maya"] {
            XCTAssertTrue(text.contains(expected), expected)
        }
        for stale in ["First", "One"] {
            XCTAssertFalse(text.contains(stale), stale)
        }
        XCTAssertEqual(text.components(separatedBy: "\n## Summary\n").count, 2, "Summary types share one heading")
    }

    func testRenamingTheMeetingRenamesItsNote() async throws {
        var meeting = try await self.saveMeeting(title: "Weekly sync", notes: "Notes")
        await self.finish(meeting)
        for title in ["Launch plan", "launch plan"] {
            meeting.title = title
            try await self.edit(meeting)
            XCTAssertEqual(try self.noteNames(), ["[FluidMeet] \(title).md"])
        }
    }

    func testRenamingReachesANoteThatHoldsOnlyASummary() async throws {
        self.preferences.enabledItems = [.summary]
        var meeting = try await self.saveMeeting(notes: "Notes")
        await self.finish(meeting)
        try await self.summarize("Summary", meeting)
        meeting.title = "Launch plan"
        try await self.edit(meeting)
        XCTAssertEqual(try self.noteNames(), ["[FluidMeet] Launch plan.md"])
        XCTAssertFalse(try self.text().contains("## Notes"))
    }

    func testTitlesThatFilesCannotHoldStayReadable() async throws {
        for (title, name) in [("1:1 with Sam", "1-1 with Sam"), ("Q3: plan [draft]", "Q3 - plan [draft]"), ("Plan #2 | final", "Plan 2 - final")] {
            let meeting = try await self.saveMeeting(title: title, notes: "Notes")
            await self.finish(meeting)
            XCTAssertTrue(try self.noteNames().contains("[FluidMeet] \(name).md"), title)
        }
    }

    func testTextChangedInObsidianIsKeptWhileOtherSectionsUpdate() async throws {
        var meeting = try await self.saveMeeting(notes: "First")
        await self.finish(meeting)
        let mine = try "My intro\n\n" + self.text().replacingOccurrences(of: "Ship Friday", with: "Ship Friday, says Maya")
        try mine.write(to: self.note(), atomically: true, encoding: .utf8)
        meeting.notes = "Second"
        meeting.transcriptSegments[0].text = "Ship Monday"
        try await self.edit(meeting)
        let text = try self.text()
        for expected in ["My intro", "Ship Friday, says Maya", "Second"] {
            XCTAssertTrue(text.contains(expected), expected)
        }
        XCTAssertEqual(text.components(separatedBy: "## Transcript").count, 2, "A changed section is not added again")
    }

    func testANewSummaryIsAddedBesideOneChangedInObsidian() async throws {
        let meeting = try await self.saveMeeting(notes: nil)
        await self.finish(meeting)
        try await self.summarize("One", meeting)
        try self.text().replacingOccurrences(of: "One", with: "One, edited").write(to: self.note(), atomically: true, encoding: .utf8)
        try await self.summarize("Two", meeting)
        XCTAssertEqual(try self.noteNames().count, 1)
        XCTAssertTrue(try self.text().contains("One, edited"))
        XCTAssertTrue(try self.text().contains("Two"))
    }

    func testTextAddedBelowASectionStaysAboveTheNextOne() async throws {
        let meeting = try await self.saveMeeting(notes: "- First")
        await self.finish(meeting)
        try self.text().replacingOccurrences(of: "- First", with: "- First\n- Mine").write(to: self.note(), atomically: true, encoding: .utf8)
        try await self.summarize("Agreed to ship", meeting)
        let text = try self.text()
        let positions = try ["- First\n- Mine", "## Summary", "Agreed to ship"].map {
            try XCTUnwrap(text.range(of: $0)?.lowerBound, $0)
        }
        XCTAssertEqual(positions, positions.sorted())
    }

    func testSummariesCannotLoadRemoteContent() async throws {
        let meeting = try await self.saveMeeting(notes: nil)
        await self.finish(meeting)
        try await self.summarize(
            "### Plan\n\n- **Ship** [notes](https://example.com)\n- a < b\n\n![](https://example.com/a) ![\u{301}](https://example.com/c) \\![](https://example.com/b) <img src=x> \\<iframe src=x>",
            meeting
        )
        let text = try self.text()
        for blocked in ["![", "<img", "<iframe"] {
            XCTAssertNil(text.range(of: blocked, options: .literal), blocked)
        }
        XCTAssertTrue(text.contains("### Plan\n\n- **Ship** [notes](https://example.com)\n- a < b"), "Other Markdown is kept")
    }

    func testAMovedNoteIsUpdatedAndADeletedOneStaysDeleted() async throws {
        var meeting = try await self.saveMeeting(notes: "First")
        await self.finish(meeting)
        let archive = self.vault.appendingPathComponent("Archive", isDirectory: true)
        try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
        let moved = archive.appendingPathComponent("My name.md")
        try FileManager.default.moveItem(at: self.note(), to: moved)

        meeting.notes = "Second"
        try await self.edit(meeting)
        XCTAssertTrue(try String(contentsOf: moved, encoding: .utf8).contains("Second"))
        XCTAssertTrue(try self.noteNames().isEmpty)

        try FileManager.default.removeItem(at: moved)
        meeting.notes = "Third"
        try await self.edit(meeting)
        XCTAssertTrue(try self.noteNames().isEmpty)
    }

    func testMeetingsWithTheSameNameNeverShareANote() async throws {
        for text in ["First", "Second", "Third", "Fourth", "Fifth"] {
            let meeting = try await self.saveMeeting(notes: text)
            await self.finish(meeting)
        }
        XCTAssertEqual(try self.noteNames().count, 5)
        XCTAssertTrue(try self.noteNames().contains("[FluidMeet] Weekly sync.md"))
    }

    func testOnlyEnabledSectionsAreExported() async throws {
        self.preferences.enabledItems = [.notes]
        let meeting = try await self.saveMeeting(notes: "Notes")
        await self.finish(meeting)
        try await self.summarize("Summary", meeting)
        XCTAssertFalse(try self.text().contains("## Transcript"))
        XCTAssertFalse(try self.text().contains("## Summary"))
    }

    func testEditingAMeetingThatWasNeverExportedDoesNotExportIt() async throws {
        let meeting = try await self.saveMeeting(notes: "Old meeting")
        try await self.edit(meeting)
        XCTAssertTrue(try self.noteNames().isEmpty)
    }

    func testMissingFolderIsReportedAndTheNextEditRetries() async throws {
        try FileManager.default.removeItem(at: self.vault)
        let meeting = try await self.saveMeeting(notes: "Notes")
        await self.finish(meeting)
        XCTAssertNotNil(self.exporter.failures["obsidian"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: self.vault.path))

        try FileManager.default.createDirectory(at: self.vault, withIntermediateDirectories: true)
        try await self.edit(meeting)
        XCTAssertNil(self.exporter.failures["obsidian"])
        XCTAssertEqual(try self.noteNames().count, 1)
    }

    func testDestinationsExportIndependently() async throws {
        let broken = StubDestination(id: "broken", fails: true)
        let working = StubDestination(id: "working")
        self.exporter = MeetingExporter(store: self.store, destinations: [broken, working, self.obsidian])
        var meeting = try await self.saveMeeting(notes: "First")
        await self.finish(meeting)
        XCTAssertNotNil(self.exporter.failures["broken"])
        XCTAssertNil(self.exporter.failures["working"])
        XCTAssertEqual(try self.noteNames().count, 1)

        meeting.notes = "Second"
        try await self.edit(meeting)
        let previous = await working.previousLocations
        XCTAssertEqual(previous, [nil, "page-1"], "Each destination gets back its own receipt")
    }

    func testFirstCompletionLimitsLaterEditsAndSummaries() async throws {
        self.preferences.enabledItems = [.notes]
        var meeting = try await self.saveMeeting(notes: "First")
        await self.finish(meeting)
        self.preferences.enabledItems = Set(MeetingExportItem.allCases)
        meeting.notes = "Second"
        try await self.edit(meeting)
        try await self.summarize("Private summary", meeting)
        let text = try self.text()
        XCTAssertTrue(text.contains("Second"))
        XCTAssertFalse(text.contains("Ship Friday"))
        XCTAssertFalse(text.contains("Private summary"))
    }

    func testLateSummaryAndRetranscriptionNeverBackfillDisabledMeeting() async throws {
        self.preferences.enabledItems = []
        let meeting = try await self.saveMeeting(notes: "Private")
        await self.finish(meeting)
        self.preferences.enabledItems = Set(MeetingExportItem.allCases)
        try await self.edit(meeting)
        try await self.summarize("Private summary", meeting)
        XCTAssertTrue(try self.noteNames().isEmpty)
    }

    func testSwitchingVaultDoesNotRedirectOrUpdateOldReceipt() async throws {
        var meeting = try await self.saveMeeting(notes: "First")
        await self.finish(meeting)
        let original = try self.text()
        self.preferences.target = self.root.path
        meeting.notes = "Second"
        try await self.edit(meeting)
        try await self.summarize("Private summary", meeting)
        XCTAssertEqual(try self.text(), original)
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: self.root.path).contains { $0.hasSuffix(".md") })
    }

    func testBookmarkMovedOutsideVaultIsNeverUpdated() async throws {
        var meeting = try await self.saveMeeting(notes: "First")
        await self.finish(meeting)
        let moved = self.root.appendingPathComponent("Outside.md")
        try FileManager.default.moveItem(at: self.note(), to: moved)
        meeting.notes = "Second"
        try await self.edit(meeting)
        try await self.summarize("Confidential", meeting)
        let text = try String(contentsOf: moved, encoding: .utf8)
        XCTAssertTrue(text.contains("First"))
        XCTAssertFalse(text.contains("Second"))
        XCTAssertFalse(text.contains("Confidential"))
        XCTAssertTrue(try self.noteNames().isEmpty)
    }

    func testCreationCollisionAndConcurrentExternalSaveArePreserved() async throws {
        var destination = self.obsidian
        destination.prepareCommit = { url in
            if url.lastPathComponent == "[FluidMeet] Weekly sync.md" {
                try Data("Other note".utf8).write(to: url, options: .withoutOverwriting)
            }
        }
        self.exporter = MeetingExporter(store: self.store, destinations: [destination])
        var meeting = try await self.saveMeeting(notes: "First")
        await self.finish(meeting)
        let collision = self.vault.appendingPathComponent("[FluidMeet] Weekly sync.md")
        XCTAssertEqual(try String(contentsOf: collision, encoding: .utf8), "Other note")
        XCTAssertEqual(try self.noteNames().count, 2)
        try FileManager.default.removeItem(at: collision)
        destination.prepareCommit = { url in
            let text = try String(contentsOf: url, encoding: .utf8)
            if !text.hasPrefix("External") {
                try ("External\n" + text).write(to: url, atomically: false, encoding: .utf8)
            }
        }
        self.exporter = MeetingExporter(store: self.store, destinations: [destination])
        meeting.notes = "Second"
        try await self.edit(meeting)
        XCTAssertTrue(try self.text().hasPrefix("External"))
        XCTAssertTrue(try self.text().contains("First"))
        let interrupted = try await self.record(meeting)
        XCTAssertEqual(interrupted.upToDate, false)
        try await self.edit(meeting)
        XCTAssertTrue(try self.text().contains("Second"))
    }

    func testClearingNotesRemovesOnlyAnUnchangedExport() async throws {
        var meeting = try await self.saveMeeting(notes: "First")
        await self.finish(meeting)
        meeting.notes = nil
        try await self.edit(meeting)
        XCTAssertFalse(try self.text().contains("## Notes"))
        XCTAssertFalse(try self.text().contains("First"))
        meeting.notes = "Second"
        try await self.edit(meeting)
        try self.text().replacingOccurrences(of: "Second", with: "Mine").write(to: self.note(), atomically: true, encoding: .utf8)
        meeting.notes = nil
        try await self.edit(meeting)
        XCTAssertTrue(try self.text().contains("Mine"))
        XCTAssertTrue(try self.text().contains("Ship Friday"))
    }

    func testClearingPreservesCopiesAmendmentsAndAmbiguousHeadings() async throws {
        var meeting = try await self.saveMeeting(notes: "Original")
        await self.finish(meeting)
        let generated = try self.text()
        let block = "## Notes\n\nOriginal"
        let note = try self.note()
        meeting.notes = nil
        for personal in [generated + "Another line\n", generated + "\n" + block + "\n",
                         generated.replacingOccurrences(of: "Original", with: "Edited") + "\n" + block + "\n",
                         generated.replacingOccurrences(of: "## Notes", with: "## My heading") + "\n" + block + "\n"] {
            try personal.write(to: note, atomically: false, encoding: .utf8)
            try await self.edit(meeting)
            XCTAssertEqual(try self.text(), personal)
        }
    }

    func testDisconnectedVaultLeavesItsReceiptDirtyUntilANewEvent() async throws {
        var meeting = try await self.saveMeeting(notes: "First")
        await self.finish(meeting)
        let original = try await self.record(meeting)
        let unplugged = self.root.appendingPathComponent("Offline")
        try FileManager.default.moveItem(at: self.vault, to: unplugged)
        try await self.summarize("Offline summary", meeting)
        let failed = try await self.record(meeting)
        XCTAssertEqual(failed.upToDate, false)
        XCTAssertEqual(failed.receipt, original.receipt)
        XCTAssertNotNil(self.exporter.failures["obsidian"])
        try FileManager.default.moveItem(at: unplugged, to: self.vault)
        meeting.title = "Later"
        try await self.edit(meeting)
        let recovered = try await self.record(meeting)
        XCTAssertEqual(recovered.upToDate, true)
        XCTAssertEqual(try self.noteNames(), ["[FluidMeet] Later.md"])
        XCTAssertTrue(try self.text().contains("Offline summary"))
        XCTAssertNil(self.exporter.failures["obsidian"])
        try FileManager.default.removeItem(at: self.note())
        try await self.edit(meeting)
        let deleted = try await self.record(meeting)
        XCTAssertEqual(deleted.upToDate, true)
        XCTAssertTrue(try self.noteNames().isEmpty)
    }

    func testAnUnreadableBookmarkDoesNotConfirmDeletion() async throws {
        var meeting = try await self.saveMeeting(notes: "First")
        await self.finish(meeting)
        let directory = try await self.store.sessionDirectory(for: meeting.id)
        let url = directory.appendingPathComponent("obsidian-export.json")
        var saved = try await self.record(meeting)
        let location = try XCTUnwrap(saved.receipt?.location)
        saved.receipt?.location = "invalid bookmark"
        try JSONEncoder().encode(saved).write(to: url, options: .atomic)
        meeting.notes = "Second"
        try await self.edit(meeting)
        var failed = try await self.record(meeting)
        XCTAssertEqual(failed.upToDate, false)
        XCTAssertEqual(failed.receipt, saved.receipt)
        XCTAssertNotNil(self.exporter.failures["obsidian"])
        XCTAssertTrue(try self.text().contains("First"))
        failed.receipt?.location = location
        try JSONEncoder().encode(failed).write(to: url, options: .atomic)
        try await self.edit(meeting)
        XCTAssertTrue(try self.text().contains("Second"))
        XCTAssertNil(self.exporter.failures["obsidian"])
    }

    func testChangingSettingsDuringSuspendedStoreReadPreventsWrite() async throws {
        let meeting = try await self.saveMeeting(notes: "Private")
        for changed in [MeetingExportPreferences(), .init(enabledItems: [.notes], target: self.root.path)] {
            self.preferences = .init(enabledItems: [.notes], target: self.vault.path)
            let (started, entered) = AsyncStream.makeStream(of: Void.self)
            let (gate, resume) = AsyncStream.makeStream(of: Void.self)
            let store = HeldExportStore(inner: self.store) {
                entered.finish()
                for await _ in gate {}
            }
            self.exporter = MeetingExporter(store: store, destinations: [self.obsidian])
            try await self.complete(meeting)
            for await _ in started {}
            self.preferences = changed
            resume.finish()
            await self.exporter.finishPending()
            XCTAssertTrue(try self.noteNames().isEmpty)
            XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: self.root.path).contains { $0.hasSuffix(".md") })
        }
    }

    func testRevocationAtCommitPreventsPublication() async throws {
        let suite = "test.export." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults, initializeDesktop: false)
        settings.meetingExportPreferences["obsidian"] = self.preferences
        let (started, entered) = AsyncStream.makeStream(of: Void.self)
        let gate = DispatchSemaphore(value: 0)
        var destination = ObsidianMeetingExportDestination(readPreferences: { settings.meetingExportPreferences["obsidian"] ?? .init() })
        destination.prepareCommit = { _ in
            entered.finish()
            if gate.wait(timeout: .now() + 5) == .timedOut { throw CancellationError() }
        }
        self.exporter = MeetingExporter(store: self.store, destinations: [destination])
        let meeting = try await self.saveMeeting(notes: "Private")
        try await self.complete(meeting)
        for await _ in started {}
        let finished = await self.exporter.finishForQuit(limit: .milliseconds(20))
        XCTAssertFalse(finished)
        let unfinished = try await self.record(meeting)
        XCTAssertEqual(unfinished.upToDate, false)
        settings.meetingExportPreferences = [:]
        gate.signal()
        await self.exporter.finishPending()
        XCTAssertTrue(try self.noteNames().isEmpty)
    }

    func testOnlyANewEventRepairsAnUnfinishedExport() async throws {
        try FileManager.default.removeItem(at: self.vault)
        var meeting = try await self.saveMeeting(notes: "Before")
        await self.finish(meeting)
        try await self.summarize("Saved while offline", meeting)
        let failed = try await self.record(meeting)
        XCTAssertEqual(failed.upToDate, false)
        try FileManager.default.createDirectory(at: self.vault, withIntermediateDirectories: true)
        self.exporter = MeetingExporter(store: self.store, destinations: [self.obsidian])
        await self.exporter.finishPending()
        XCTAssertTrue(try self.noteNames().isEmpty)
        meeting.notes = "After"
        try await self.edit(meeting)
        let text = try self.text()
        for section in ["After", "Ship Friday", "Saved while offline"] { XCTAssertTrue(text.contains(section)) }
        let repaired = try await self.record(meeting)
        XCTAssertEqual(repaired.upToDate, true)
    }

    func testOneWaitingUpdateUsesTheNewestStateAndNeverLoadsAudio() async throws {
        var meeting = try await self.saveMeeting(notes: "First")
        let destination = StubDestination(id: "count")
        let (started, entered) = AsyncStream.makeStream(of: Void.self)
        let (gate, resume) = AsyncStream.makeStream(of: Void.self)
        let held = HeldExportStore(inner: self.store) {
            entered.finish()
            for await _ in gate {}
        }
        self.exporter = MeetingExporter(store: held, destinations: [destination])
        try await self.complete(meeting)
        for await _ in started {}
        for _ in 1...40 { self.exporter.meetingEdited(meeting.id) }
        meeting.notes = "Newest"
        try await self.store.save(meeting)
        self.exporter.meetingEdited(meeting.id)
        resume.finish()
        await self.exporter.finishPending()
        let writes = await destination.previousLocations
        let last = await destination.lastSections
        XCTAssertEqual(writes, [nil, "page-1"])
        XCTAssertEqual(last.first?.markdown, "## Notes\n\nNewest")
    }

    func testGroundedSummaryExportsValidatedSourcesOnlyWithOriginalConsent() async throws {
        let meeting = try await self.saveMeeting(notes: nil)
        let segment = try XCTUnwrap(meeting.transcriptSegments.first)
        let document = PichiMeetingSummaryDocument(summary: [.init(text: "Launch <img src=x> ![](https://example.org)",
            evidence: [.init(segmentID: segment.id, quote: segment.text)])], decisions: [], actions: [], openQuestions: [])
        var artifact = PichiMeetingSummaryArtifact(version: 6, transcriptHash: "outdated",
            configurationIdentity: "fixture", generatedAt: Date(), document: document)
        let directory = try await self.store.sessionDirectory(for: meeting.id)
        let url = directory.appendingPathComponent("pichi-meeting-summary.json")
        self.preferences.enabledItems = [.summary]
        await self.finish(meeting)
        try JSONEncoder().encode(artifact).write(to: url)
        self.exporter.groundedSummarySaved(meeting.id, language: "en")
        await self.exporter.finishPending()
        XCTAssertTrue(try self.noteNames().isEmpty)
        artifact.transcriptHash = PichiMeetingSummaryInput.fingerprint(meeting)
        try JSONEncoder().encode(artifact).write(to: url)
        self.preferences.enabledItems = [.notes]
        self.exporter.groundedSummarySaved(meeting.id, language: "en")
        await self.exporter.finishPending()
        XCTAssertTrue(try self.noteNames().isEmpty)
        self.preferences.enabledItems = [.summary]
        self.exporter.groundedSummarySaved(meeting.id, language: "en")
        await self.exporter.finishPending()
        let text = try self.text()
        XCTAssertTrue(text.contains("## Recap"))
        XCTAssertTrue(text.contains("> Ship Friday"))
        XCTAssertFalse(text.contains("<img"))
        XCTAssertFalse(text.contains("!["))
        XCTAssertFalse(text.contains("## Transcript"))
    }

    // MARK: - Fixtures

    func testNoFileProtectedUnfinishedAndForeignSessionsCannotExport() async throws {
        var session = try await self.saveMeeting(notes: "Local only")
        XCTAssertTrue(MeetingExportRun.canExport(session, profileID: "guest"))
        XCTAssertFalse(MeetingExportRun.canExport(session, profileID: "other"))
        session.audioStorageMode = .memoryOnly
        XCTAssertFalse(MeetingExportRun.canExport(session, profileID: "guest"))
        session.audioStorageMode = .retainedFiles
        session.requiresEncryptedPersistence = true
        XCTAssertFalse(MeetingExportRun.canExport(session, profileID: "guest"))
        session.requiresEncryptedPersistence = false
        session.state = .recording
        XCTAssertFalse(MeetingExportRun.canExport(session, profileID: "guest"))
    }

    func testEnablingExportAfterCompletionDoesNotPublishAnOlderMeeting() async throws {
        let meeting = try await self.saveMeeting(notes: "Private")
        self.preferences.enabledItems = []
        try await self.complete(meeting)
        self.preferences.enabledItems = [.notes]
        await self.exporter.finishPending()
        XCTAssertEqual(try self.noteNames(), [])
    }

    func testRetiredProfileKeepsItsOriginalGrantWithoutPublishing() async throws {
        let meeting = try await self.saveMeeting(notes: "Private")
        try await self.complete(meeting)
        self.preferences.enabledItems = []
        await self.exporter.finishPending()
        XCTAssertEqual(try self.noteNames(), [])
        self.preferences.enabledItems = [.notes]
        let next = try await self.saveMeeting(notes: "Next")
        try await self.complete(next)
        await self.exporter.retireProfile()
        await self.exporter.finishPending()
        XCTAssertEqual(try self.noteNames(), [])
        let stored = try await self.record(next)
        XCTAssertEqual(stored.authorizedItems, [.notes])
        XCTAssertEqual(stored.upToDate, false)
        self.preferences.enabledItems = [.notes, .transcript]
        try await self.edit(next)
        XCTAssertTrue(try self.text().contains("Next"))
        XCTAssertFalse(try self.text().contains("Ship Friday"))
    }

    func testSettingsAreOffByDefaultAndEachProfileExportsOnlyItsOwnSelection() async throws {
        let first = "test.export." + UUID().uuidString
        let second = "test.export." + UUID().uuidString
        let a = try XCTUnwrap(UserDefaults(suiteName: first))
        let b = try XCTUnwrap(UserDefaults(suiteName: second))
        defer {
            a.removePersistentDomain(forName: first)
            b.removePersistentDomain(forName: second)
        }
        let settings = SettingsStore(defaults: a, initializeDesktop: false)
        let other = SettingsStore(defaults: b, initializeDesktop: false)
        let key = ObsidianMeetingExportDestination.destinationID
        let destination = ObsidianMeetingExportDestination(readPreferences: { settings.meetingExportPreferences[key] ?? .init() })
        let exporter = MeetingExporter(store: self.store, destinations: [destination])
        let session = try await self.saveMeeting(notes: "Only notes")
        XCTAssertTrue(destination.preferences().enabledItems.isEmpty)
        try await self.complete(session, exporter: exporter)
        await exporter.finishPending()
        XCTAssertEqual(try self.noteNames(), [])
        settings.meetingExportPreferences[key] = .init(enabledItems: [.notes], target: self.vault.path)
        XCTAssertTrue(other.meetingExportPreferences.isEmpty)
        let fresh = try await self.saveMeeting(notes: "Only notes")
        try await self.complete(fresh, exporter: exporter)
        await exporter.finishPending()
        XCTAssertTrue(try self.text().contains("Only notes"))
        XCTAssertFalse(try self.text().contains("Ship Friday"))
    }

    private var obsidian: ObsidianMeetingExportDestination {
        ObsidianMeetingExportDestination(readPreferences: { [weak self] in self?.preferences ?? .init() })
    }

    private func finish(_ meeting: MeetingSession) async {
        do { try await self.complete(meeting) } catch { XCTFail("\(error)") }
        await self.exporter.finishPending()
    }

    private func complete(_ meeting: MeetingSession, exporter: MeetingExporter? = nil) async throws {
        let directory = try await self.store.sessionDirectory(for: meeting.id)
        (exporter ?? self.exporter).meetingFinished(meeting, in: directory)
    }

    private func record(_ meeting: MeetingSession) async throws -> MeetingExportRun.Record {
        let directory = try await self.store.sessionDirectory(for: meeting.id)
        let data = try Data(contentsOf: directory.appendingPathComponent("obsidian-export.json"))
        return try JSONDecoder().decode(MeetingExportRun.Record.self, from: data)
    }

    private func edit(_ meeting: MeetingSession) async throws {
        try await self.store.save(meeting)
        self.exporter.meetingEdited(meeting.id)
        await self.exporter.finishPending()
    }

    private func summarize(_ text: String, _ meeting: MeetingSession, kind: MeetingSummaryKind = .executive) async throws {
        let saved = MeetingSummaryController.SavedSummary(transcriptHash: "hash", modelID: "model", text: text, providerID: "fixture")
        let directory = try await self.store.sessionDirectory(for: meeting.id)
        try JSONEncoder().encode(saved).write(to: directory.appendingPathComponent("manual-summary-\(kind.rawValue).json"))
        self.exporter.meetingSummarized(meeting.id, kind: kind)
        await self.exporter.finishPending()
    }

    private func noteNames() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: self.vault.path).filter { $0.hasSuffix(".md") }
    }

    private func note() throws -> URL {
        try self.vault.appendingPathComponent(XCTUnwrap(self.noteNames().first))
    }

    private func text() throws -> String {
        try String(contentsOf: self.note(), encoding: .utf8)
    }

    private func saveMeeting(title: String = "Weekly sync", notes: String?) async throws -> MeetingSession {
        var session = MeetingSession(
            configuration: MeetingCaptureConfiguration(
                mode: .inRoom,
                title: title,
                microphone: MeetingMicrophoneIdentity(captureDeviceID: "mic", displayName: "Mic")
            ),
            startedAt: Date(timeIntervalSince1970: 1_700_000_000),
            timebase: MeetingTimebaseMetadata(startedHostTime: 1, machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil)
        )
        let track = MeetingAudioTrack(
            id: UUID(),
            kind: .microphone,
            sourceIdentifier: "mic",
            sourceDisplayName: "Mic",
            format: nil,
            timebase: session.timebase,
            health: .waiting,
            chunks: []
        )
        session.audioTracks = [track]
        session.transcriptSegments = [MeetingTranscriptSegment(
            id: UUID(),
            start: MeetingMediaTime(value: 0, timescale: 1000),
            end: MeetingMediaTime(value: 1000, timescale: 1000),
            sourceTrackID: track.id,
            speakerID: nil,
            text: "Ship Friday",
            revision: 1,
            status: .final,
            overlap: .none,
            completeness: .complete
        )]
        session.endedAt = session.startedAt.addingTimeInterval(60)
        session.state = .completed
        session.notes = notes
        try await self.store.create(session)
        return session
    }
}

@MainActor
final class MeetingLifecycleTests: XCTestCase {
    private let id = UUID()
    private let other = UUID()

    func testLateCaptureEventsCannotReviveAStoppedRecording() {
        for state in [MeetingCoordinatorState.stopping(self.id), .processing(self.id, .pending), .completed(self.id), .interrupted(self.id)] {
            XCTAssertNil(state.next(on: .degrade(self.id)))
            XCTAssertNil(state.next(on: .recover(self.id)))
            XCTAssertNil(state.next(on: .startRecording(self.id, degraded: false)))
        }
    }

    func testAnotherMeetingCannotTakeOverOneInProgress() {
        let states: [MeetingCoordinatorState] = [
            .preparing(self.id), .recording(self.id), .recordingDegraded(self.id), .stopping(self.id), .processing(self.id, .pending),
        ]
        for state in states {
            for action in [MeetingAction.prepare(self.other), .process(self.other, .pending), .finish(self.other), .interrupt(self.other)] {
                XCTAssertNil(state.next(on: action), "\(action) in \(state)")
            }
        }
    }
}

/// Stands in for an app reached by API: its target and receipts are page IDs, not files.
private actor StubDestination: MeetingExportDestination {
    nonisolated let id: String
    nonisolated let name = "Stub"
    private let fails: Bool
    private(set) var previousLocations: [String?] = []
    private(set) var lastSections: [MeetingExportSection] = []

    init(id: String, fails: Bool = false) {
        self.id = id
        self.fails = fails
    }

    @MainActor func preferences() -> MeetingExportPreferences {
        .init(enabledItems: [.notes], target: "parent-page")
    }

    func write(
        _ document: MeetingExportDocument,
        to _: String,
        previous: MeetingExportReceipt?,
        isEdit _: Bool
    ) async throws -> MeetingExportReceipt {
        if self.fails { throw URLError(.notConnectedToInternet) }
        self.lastSections = document.sections
        self.previousLocations.append(previous?.location)
        return .init(location: "page-\(self.previousLocations.count)", title: document.title, sections: document.sections)
    }
}

@MainActor
final class RecordingMeetingHook: MeetingLifecycleHook {
    private(set) var finished: [MeetingSessionID] = []
    private(set) var edited: [MeetingSessionID] = []
    private(set) var summarized: [MeetingSummaryKind] = []

    func meetingFinished(_ session: MeetingSession, in _: URL) {
        self.finished.append(session.id)
    }

    func meetingEdited(_ id: MeetingSessionID) {
        self.edited.append(id)
    }

    func meetingSummarized(_: MeetingSessionID, kind: MeetingSummaryKind) {
        self.summarized.append(kind)
    }
}

private struct HeldExportStore: MeetingSessionStoring {
    let inner: any MeetingSessionStoring
    let hold: @Sendable () async -> Void

    func loadTranscript(id: MeetingSessionID) async throws -> MeetingSession? {
        await self.hold()
        return try await self.inner.loadTranscript(id: id)
    }

    func loadAll() async throws -> [MeetingSession] { try await self.inner.loadAll() }
    func loadExistingSource(id: MeetingSessionID, expectedOwnership: MeetingProfileOwnership) async throws -> (session: MeetingSession, directory: URL)? {
        try await inner.loadExistingSource(id: id, expectedOwnership: expectedOwnership)
    }
    func deleteAudioFiles(for id: MeetingSessionID, expectedOwnership: MeetingProfileOwnership) async throws {
        try await inner.deleteAudioFiles(for: id, expectedOwnership: expectedOwnership)
    }
    func create(_ session: MeetingSession) async throws { try await self.inner.create(session) }
    func save(_ session: MeetingSession) async throws { try await self.inner.save(session) }
    func load(id _: MeetingSessionID) async throws -> MeetingSession? { XCTFail("Export must not reconcile audio"); return nil }
    func loadRecoverable() async throws -> [MeetingSession] { try await self.inner.loadRecoverable() }
    func sessionDirectory(for id: MeetingSessionID) async throws -> URL { try await self.inner.sessionDirectory(for: id) }
    func existingSessionDirectory(for id: MeetingSessionID) async throws -> URL? { try await self.inner.existingSessionDirectory(for: id) }
    func delete(id: MeetingSessionID) async throws { try await self.inner.delete(id: id) }
    func deleteAudioFiles(for id: MeetingSessionID) async throws { try await self.inner.deleteAudioFiles(for: id) }
}
