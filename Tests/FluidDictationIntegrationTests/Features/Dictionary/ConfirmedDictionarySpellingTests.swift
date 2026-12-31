@testable import FluidVoice_Debug
import Foundation
import XCTest

#if DEBUG
@MainActor
final class ConfirmedDictionarySpellingTests: XCTestCase {
    private typealias Worker = DictionaryAudioLearningService
    private typealias Entry = SettingsStore.CustomDictionaryEntry
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var settings: SettingsStore!
    private var rejections: DictionaryTextRejectionStore!
    private var history: TranscriptionHistoryStore!
    private let historyQueue = DispatchQueue(label: "test.confirmed.spelling.history", qos: .utility)
    private weak var writer: TranscriptionHistoryWriter?
    private var store: PronunciationDictionaryStore!
    private var worker: Worker!
    private var panel: DictionaryCorrectionOverlayController!
    private var service: HistoryDictionaryAudioLearningService!
    private var now = Date()
    private var advanceOnClockRead: TimeInterval = 0
    private var restoreRecognizer: (() -> Void)?

    override func setUp() async throws {
        try await super.setUp()
        // A first-use logger must bind to the test host's profile. Otherwise
        // the first diagnostic pins this temporary guest after its teardown.
        _ = FileLogger.shared
        let previous = (PrivateProfileStorage.current, PrivateProfileStorage.acceptsNewWork)
        PrivateProfileStorage.select(try PrivateProfileStorage.proposed(context: nil, generation: UUID(), legacyRootDirectory: self.directory))
        addTeardownBlock { @MainActor [self] in
            await self.worker?.prepareForPrivateProfileTransition()
            self.restoreRecognizer?()
            self.panel?.concealPrivatePresentation()
            defer {
                PrivateProfileStorage.select(previous.0)
                if !previous.1 { PrivateProfileStorage.closeAdmission() }
            }
            await self.history?.finishPendingWrites()
            try await self.history?.prepareForProfileTransition()
            self.service = nil
            self.history = nil
            // A continuation can resume before the queue releases its final block.
            await withCheckedContinuation { done in
                self.historyQueue.async { done.resume() }
            }
            guard self.writer == nil else { return XCTFail("History writer retained after fixture teardown") }
            if FileManager.default.fileExists(atPath: self.directory.path) { try FileManager.default.removeItem(at: self.directory) }
        }
        try FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
        let defaults = try XCTUnwrap(CorrectionMemoryDefaults(suiteName: nil))
        self.settings = SettingsStore(defaults: defaults, initializeDesktop: false)
        self.settings.automaticDictionaryLearningEnabled = true
        self.rejections = DictionaryTextRejectionStore(defaults: defaults)
        let writer = TranscriptionHistoryWriter(defaults: defaults,
            url: self.directory.appendingPathComponent("history.sqlite3"),
            queue: self.historyQueue)
        self.writer = writer
        self.history = TranscriptionHistoryStore(writer: writer)
        try await self.history.waitUntilLoaded()
        self.store = PronunciationDictionaryStore(fileURL: self.directory.appendingPathComponent("audio.json"))
        self.worker = Worker(store: self.store,
            settings: self.settings,
            textRejections: self.rejections,
            ownershipNow: { [unowned self] in
                defer { self.now.addTimeInterval(self.advanceOnClockRead) }
                return self.now
            },
            extract: { .init(values: [1, 0], sourceFrameCount: 4, modelKey: $0.modelKey) },
            canProcessHistory: { true })
        self.panel = DictionaryCorrectionOverlayController(audioLearning: self.worker, presentsPanel: false)
        self.service = HistoryDictionaryAudioLearningService(historyStore: self.history, learning: self.worker, overlay: self.panel)
    }

    private func add(_ text: String) -> UUID {
        let row = TranscriptionHistoryEntry(rawText: text, processedText: text, appName: "Fixture", windowTitle: "", wasAIProcessed: false)
        self.history.restore(from: [row] + self.history.entries)
        return row.id
    }

    @discardableResult
    private func edit(_ id: UUID, _ heard: String, _ label: String) throws -> Bool {
        let previous = try XCTUnwrap(self.history.entries.first { $0.id == id })
        let before = previous.sourceTranscriptText
        let range = (before as NSString).range(of: heard)
        let edit = try XCTUnwrap(DictionaryInlineTextEdit(sourceText: before, range: range))
        let change = try XCTUnwrap(DictionaryInlineCorrection(edit: edit, replacement: label, canonicalTerms: self.worker.dictionaryEntries.map(\.replacement)))
        let profile = PrivateProfileStorage.current
        XCTAssertTrue(self.history.applyWordCorrection(entryID: id,
            expectedText: before,
            range: range,
            replacement: label,
            profile: profile,
            isOriginal: true,
            confirmationRange: change.candidate?.sourceUTF16Range))
        defer { self.service.retractReplacedApproval(previous: previous, range: range, profile: profile) }
        guard let candidate = change.candidate, let selected = candidate.sourceUTF16Range,
              let selection = DictionaryHistoryWordSelection(entryID: id, sourceText: before, range: selected, isOriginal: true) else { return false }
        return self.service.enqueueInline(candidate: candidate, selection: selection, expectedText: change.plan.text, correctionPlan: change.plan)
    }

    private func replay(_ input: String) -> String {
        DictionaryReplacementRule.applyToDictation(input,
            rules: DictionaryReplacementRule.compile(for: self.worker.dictionaryEntries),
            isRejected: self.rejections.rejectionCheck())
    }

    private func field(_ spelling: String, _ label: String, dictation: UUID = UUID()) throws -> Worker.SavedCorrection {
        var candidate = AutomaticDictionaryCorrectionCandidate(heardText: spelling, correctedText: label)
        candidate.observationID = "\(dictation):0:\(spelling.utf16.count)"
        return try XCTUnwrap(self.worker.saveCorrectionWithoutAudio(candidate: candidate, evidenceID: candidate.id, learnSpelling: true, isValid: { true }))
    }

    func testHistoryAddsOnlyTheEditedVariantWithoutAudioAndOverlayUndoKeepsFieldRule() async throws {
        await Worker.prepareSpellingLookup()
        let field = try self.field("пиччи", "Pichi")
        let id = self.add("📌 Pichhii, Pichhii.")
        let controls = ["пить", "печь", "cloud", "Pichhiix", "Pichhii2", "xPichhii", "Pichhii_deck", "Pichi"]
        XCTAssertEqual(self.replay("Pichhii!"), "Pichhii!")
        XCTAssertTrue(try self.edit(id, "Pichhii", "Pichi"))
        await self.worker.finishHistoryEdits()
        XCTAssertEqual(self.worker.dictionaryEntries.map(\.id), [field.entry.id])
        XCTAssertEqual(self.worker.dictionaryEntries.first?.triggers, ["пиччи", "Pichhii"])
        XCTAssertEqual(self.replay("«Pichhii», ПИЧЧИ."), "«Pichi», Pichi.")
        XCTAssertEqual(controls.map(self.replay), controls)
        XCTAssertEqual(self.history.entries.first?.sourceTranscriptText, "📌 Pichi, Pichi.")
        XCTAssertEqual(self.worker.pendingCount, 0)
        let row = try XCTUnwrap(self.panel.presentedSessions.first)
        XCTAssertEqual(row.savedCorrection?.addedTrigger, "Pichhii")
        XCTAssertEqual(row.savedCorrection?.audioWasSaved, false)
        row.undoSavedCorrection()
        let limit = ContinuousClock.now.advanced(by: .seconds(3))
        while row.isUndoingSavedCorrection, ContinuousClock.now < limit { await Task.yield() }
        XCTAssertEqual(self.worker.dictionaryEntries, [field.entry])
        XCTAssertEqual(self.history.entries.first?.sourceTranscriptText, "📌 Pichi, Pichi.")
        XCTAssertEqual(self.replay("Pichhii!"), "Pichhii!")
    }

    func testSecondIndependentHistoryEditCanAddAnExactRareSpelling() async throws {
        let entry = Entry(triggers: ["existing"], replacement: "Pichhii")
        self.settings.customDictionaryEntries = [entry]
        let first = self.add("Zarbina, Zarbina.")
        XCTAssertTrue(try self.edit(first, "Zarbina", "Pichhii"))
        await self.worker.finishHistoryEdits()
        XCTAssertEqual(self.worker.dictionaryEntries, [entry])
        XCTAssertEqual(self.service.enqueueSavedCorrection(entryID: first, fragmentIndex: 0, expectedSourceText: "Pichhii, Pichhii."), 0)
        XCTAssertTrue(try self.field("Zarbina", "Pichhii").wasAlreadyPresent)
        XCTAssertEqual(self.worker.dictionaryEntries, [entry])
        XCTAssertTrue(try self.edit(self.add("Open Zarbina"), "Zarbina", "Pichhii"))
        await self.worker.finishHistoryEdits()
        XCTAssertEqual(self.worker.dictionaryEntries.first?.triggers, ["existing", "Zarbina"])
        XCTAssertEqual(self.replay("Zarbina, Zarbino, Zarbina2"), "Pichhii, Zarbino, Zarbina2")
        XCTAssertTrue(try self.edit(self.add("Zarbina"), "Zarbina", "Pichhii"))
        await self.worker.finishHistoryEdits()
        XCTAssertEqual(self.panel.presentedSessions.count, 1)
        let receipt = try XCTUnwrap(self.panel.presentedSessions.first?.savedCorrection)
        let removed = try await self.worker.undoSavedCorrection(receipt)
        XCTAssertTrue(removed)
        XCTAssertEqual(self.worker.dictionaryEntries, [entry])
    }

    func testFieldRepeatRequiresDistinctCurrentApprovalsAndUndoRetiresTheFirst() async throws {
        await Worker.prepareSpellingLookup()
        let source = UUID()
        let first = try self.field("Zarbina", "Pichhii", dictation: source)
        XCTAssertNil(first.addedTrigger)
        let removed = try await self.worker.undoSavedCorrection(first)
        XCTAssertTrue(removed)
        XCTAssertNil(try self.field("Zarbina", "Pichhii", dictation: source).addedTrigger)
        XCTAssertNil(try self.field("ZARBINA", "Pichhii", dictation: source).addedTrigger)
        self.now.addTimeInterval(601)
        XCTAssertNil(try self.field("Zarbina", "Pichhii").addedTrigger)
        let second = try self.field("Zarbina", "Pichhii")
        XCTAssertEqual(second.addedTrigger, "Zarbina")
        XCTAssertTrue(try self.field("ZARBINA", "Pichhii").wasAlreadyPresent)
        XCTAssertEqual(self.worker.dictionaryEntries.first?.triggers, ["Zarbina"])
        let undone = try await self.worker.undoSavedCorrection(second)
        XCTAssertTrue(undone)
        XCTAssertEqual(self.worker.dictionaryEntries.first?.triggers, [])
    }

    func testRepetitionNeverOverridesARefusalCaseOrAnotherRule() async throws {
        await Worker.prepareSpellingLookup()
        let entry = Entry(triggers: ["existing"], replacement: "Pichi")
        let exact = Entry(triggers: ["other"], replacement: "Pichi", caseSensitive: true)
        let competitor = Entry(triggers: ["PiChHii Studio"], replacement: "Another", caseSensitive: true)
        let alias = Entry(triggers: ["Pichi"], replacement: "Other")
        for entries in [[exact], [entry, competitor], [entry, alias], [entry, exact]] {
            XCTAssertNil(Worker.correctionTarget(heard: "Pichhii", corrected: "Pichi", entries: entries, repeated: { _ in true }, rejections: self.rejections)?.addedTrigger)
        }
        for word in ["Monday", "voice", "cloud", "пить", "часы", "Pichi", "pichi", "Zarbina Desk", "Zarbina2"] {
            XCTAssertNil(Worker.correctionTarget(heard: word, corrected: "Pichi", entries: [entry], repeated: { _ in true }, rejections: self.rejections)?.addedTrigger, word)
        }
        self.settings.customDictionaryEntries = [entry]
        XCTAssertTrue(self.rejections.remember(entryID: entry.id, label: entry.replacement, heard: "pichhii"))
        for _ in 0..<2 {
            XCTAssertTrue(try self.edit(self.add("Pichhii"), "Pichhii", "Pichi"))
            await self.worker.finishHistoryEdits()
            XCTAssertTrue(try self.field("Pichhii", "Pichi").protectedSpelling)
        }
        XCTAssertEqual(self.worker.dictionaryEntries, [entry])
        XCTAssertTrue(self.rejections.rejects(entryID: entry.id, label: entry.replacement, heard: "Pichhii"))
    }

    func testRevisionRetractsOnlyItsOwnRuleAndDoesNotTeachTheIntermediateText() async throws {
        let id = self.add("Open Zarbina.")
        XCTAssertTrue(try self.edit(id, "Zarbina", "Zorbina"))
        await self.worker.finishHistoryEdits()
        XCTAssertEqual(self.replay("Zarbina"), "Zorbina")
        XCTAssertTrue(try self.edit(id, "Zorbina", "Zorbino"))
        await self.worker.finishHistoryEdits()
        XCTAssertEqual(self.worker.dictionaryEntries.map(\.replacement), ["Zorbino"])
        XCTAssertEqual(self.replay("Zarbina, Zorbina."), "Zorbino, Zorbina.")
        XCTAssertEqual(self.panel.presentedSessions.count, 1)
    }

    func testDeletingOrInvalidatingAConfirmedWordRetractsOnlyItsOwnApproval() async throws {
        let initial = Entry(triggers: ["manual"], replacement: "Zorbina")
        self.settings.customDictionaryEntries = [initial]
        for replacement in ["", "???"] {
            let id = self.add("📌 Open Zarbina.")
            XCTAssertTrue(try self.edit(id, "Zarbina", "Zorbina"))
            await self.worker.finishHistoryEdits()
            XCTAssertEqual(self.replay("Zarbina"), "Zorbina")
            let previous = try XCTUnwrap(self.history.entries.first)
            let range = try XCTUnwrap(previous.sourceFragments.first?.range)
            self.service.retractReplacedApproval(previous: previous, range: range, profile: PrivateProfileStorage.current)
            await self.worker.finishHistoryEdits()
            XCTAssertEqual(self.replay("Zarbina"), "Zorbina", "The same approval is still current")
            _ = try self.edit(id, "Zorbina", replacement)
            await self.worker.finishHistoryEdits()
            XCTAssertEqual(self.worker.dictionaryEntries, [initial])
            XCTAssertEqual(self.replay("Zarbina"), "Zarbina")
            XCTAssertTrue(self.panel.presentedSessions.isEmpty)
        }
    }

    func testRetractionPreservesEachIndependentHistoryConfirmationUntilTheLastOneIsGone() async throws {
        for order in [[0, 1, 2], [2, 1, 0]] {
            let entries = (0..<3).map { self.add("Open Zarbina #\($0)") }
            for id in entries { XCTAssertTrue(try self.edit(id, "Zarbina", "Zorbina")) }
            await self.worker.finishHistoryEdits()
            for (index, row) in order.enumerated() {
                _ = try self.edit(entries[row], "Zorbina", "")
                await self.worker.finishHistoryEdits()
                XCTAssertEqual(self.replay("Zarbina"), index == 2 ? "Zarbina" : "Zorbina")
            }
            XCTAssertTrue(self.worker.dictionaryEntries.isEmpty)
        }
    }

    private func confirmSpelling(_ id: UUID) throws -> (edit: Worker.HistoryEdit, word: Worker.SavedCorrection?) {
        let request = UUID(), range = NSRange(location: 5, length: 7)
        let sample = HistoryDictionaryAudioLearningService.sampleID(for: request, modelKey: "synthetic")
        XCTAssertTrue(self.history.applyWordCorrection(entryID: id,
            expectedText: "Open Zarbina",
            range: range,
            replacement: "Zorbina",
            profile: PrivateProfileStorage.current,
            isOriginal: true,
            confirmationRange: range))
        let row = try XCTUnwrap(self.history.entries.first { $0.id == id })
        let approval = try XCTUnwrap(row.sourceFragments.first?.correctionID)
        let edit = Worker.HistoryEdit(entryID: id,
            original: range,
            approvalID: approval,
            requestID: request,
            history: self.history)
        let receipt = self.worker.saveCorrectionWithoutAudio(candidate: .init(heardText: "Zarbina", correctedText: "Zorbina"),
            evidenceID: sample,
            learnSpelling: true,
            history: edit,
            isValid: { true })
        return (edit, receipt)
    }

    private func saveAudio(_ edit: Worker.HistoryEdit, target: Entry? = nil, acoustic: Bool = false) async throws -> Worker.SavedCorrection {
        let request = try XCTUnwrap(edit.requestID)
        let sample = HistoryDictionaryAudioLearningService.sampleID(for: request, modelKey: "synthetic")
        let target = try XCTUnwrap(target ?? self.worker.dictionaryEntries.first)
        let evidence = DictionaryLearningAudioEvidence(recordingID: edit.entryID,
            modelKey: "synthetic",
            observedText: "Zarbina",
            sourceWordRange: 0..<1,
            sourceSampleRange: 0..<3,
            focalSampleRange: 1..<3,
            samples: [0, 0.25, -0.25])
        let done = expectation(description: "Audio saved")
        var saved: Worker.SavedCorrection?
        XCTAssertTrue(self.worker.enqueue(entry: target,
            evidenceID: request,
            acousticEdit: acoustic ? edit : nil,
            isValid: { true },
            didPersist: { saved = $0; done.fulfill() },
            didFail: { done.fulfill() },
            prepare: { evidence }))
        await fulfillment(of: [done], timeout: 3)
        let receipt = try XCTUnwrap(saved)
        XCTAssertTrue(receipt.audioWasSaved)
        XCTAssertFalse(receipt.wasAlreadyPresent)
        XCTAssertEqual(receipt.id, sample)
        return receipt
    }

    func testLateAudioDoesNotRestartTheLifetimeOfTheTextRule() async throws {
        await Worker.prepareSpellingLookup()
        let original = try self.confirmSpelling(self.add("Open Zarbina"))
        let word = try XCTUnwrap(original.word)
        self.now.addTimeInterval(10)
        let first = try await self.saveAudio(original.edit)
        XCTAssertEqual(first.id, word.id)
        self.now.addTimeInterval(591)
        XCTAssertFalse(self.worker.ownsHistoryApproval(original.edit))
        let other = Entry(triggers: [], replacement: "Qqtemix")
        self.settings.customDictionaryEntries.append(other)
        let next = Worker.HistoryEdit(entryID: original.edit.entryID, original: original.edit.original, approvalID: UUID(), requestID: UUID())
        let second = try await self.saveAudio(next, target: other)
        let clips = try await self.samples()
        XCTAssertEqual(Set(clips.compactMap(\.originalAudioID)), [first.id, second.id])
        XCTAssertEqual(self.worker.dictionaryEntries, [word.entry, other])
        XCTAssertEqual(self.replay("Zarbina"), "Zorbina")
    }

    func testLateConfirmationMayRemoveOnlyItsOwnAudioAfterTheRuleExpires() async throws {
        await Worker.prepareSpellingLookup()
        let first = try self.confirmSpelling(self.add("Open Zarbina"))
        let word = try XCTUnwrap(first.word)
        let original = try await self.saveAudio(first.edit)
        self.now.addTimeInterval(599)
        let repeated = try self.confirmSpelling(self.add("Open Zarbina"))
        XCTAssertNil(repeated.word)
        self.now.addTimeInterval(2)
        let added = try await self.saveAudio(repeated.edit, acoustic: true)
        XCTAssertNil(added.addedTrigger)
        XCTAssertFalse(self.worker.ownsHistoryApproval(first.edit))
        XCTAssertTrue(self.worker.ownsHistoryApproval(repeated.edit))
        _ = try self.edit(repeated.edit.entryID, "Zorbina", "")
        let remaining = try await self.samples()
        XCTAssertEqual(remaining.compactMap(\.originalAudioID), [original.id])
        XCTAssertEqual(self.worker.dictionaryEntries, [word.entry])
        XCTAssertEqual(self.replay("Zarbina"), "Zorbina")
    }

    func testExpiryBetweenStagingAndPublicationCannotRetireTheOldRule() async throws {
        await Worker.prepareSpellingLookup()
        let first = try self.confirmSpelling(self.add("Open Zarbina"))
        let word = try XCTUnwrap(first.word)
        let original = try await self.saveAudio(first.edit)
        self.now.addTimeInterval(599)
        let other = Entry(triggers: [], replacement: "Qqtemix")
        self.settings.customDictionaryEntries.append(other)
        let evidence = DictionaryLearningAudioEvidence(recordingID: first.edit.entryID,
            modelKey: "synthetic",
            observedText: "Zarbina",
            sourceWordRange: 0..<1,
            sourceSampleRange: 0..<3,
            focalSampleRange: 1..<3,
            samples: [0, 0.25, -0.25])
        var confirmed = false
        XCTAssertTrue(self.worker.enqueue(entry: other,
            evidenceID: UUID(),
            isValid: { true },
            publishTarget: {
                confirmed = true
                self.now.addTimeInterval(1)
                return .unchanged
            },
            didPersist: { _ in XCTFail("Ownership expired before commit") },
            prepare: { evidence }))
        let clips = try await self.samples()
        XCTAssertTrue(confirmed)
        XCTAssertEqual(clips.compactMap(\.originalAudioID), [original.id])
        XCTAssertFalse(self.worker.ownsHistoryApproval(first.edit))
        XCTAssertEqual(self.worker.dictionaryEntries, [word.entry, other])
        XCTAssertEqual(self.replay("Zarbina"), "Zorbina")
    }

    func testIndependentAudioOutlivesTheOlderTextApprovalButDoesNotOwnItsSpelling() async throws {
        await Worker.prepareSpellingLookup()
        let first = try self.confirmSpelling(self.add("Open Zarbina"))
        let word = try XCTUnwrap(first.word)
        let original = try await self.saveAudio(first.edit)
        self.now.addTimeInterval(599)
        let second = try self.confirmSpelling(self.add("Open Zarbina"))
        XCTAssertNil(second.word)
        _ = try await self.saveAudio(second.edit, acoustic: true)
        self.now.addTimeInterval(1)
        XCTAssertFalse(self.worker.ownsHistoryApproval(first.edit))
        XCTAssertTrue(self.worker.ownsHistoryApproval(second.edit))
        _ = try self.edit(second.edit.entryID, "Zorbina", "")
        let clips = try await self.samples()
        XCTAssertEqual(clips.compactMap(\.originalAudioID), [original.id])
        XCTAssertEqual(self.worker.dictionaryEntries, [word.entry])
        XCTAssertEqual(self.replay("Zarbina"), "Zorbina")
    }

    func testConfirmationCanRetractItsClipWhileWordExpiresDuringUndo() async throws {
        await Worker.prepareSpellingLookup()
        let first = try self.confirmSpelling(self.add("Open Zarbina"))
        let word = try XCTUnwrap(first.word)
        let original = try await self.saveAudio(first.edit)
        self.now.addTimeInterval(590)
        let second = try self.confirmSpelling(self.add("Open Zarbina"))
        XCTAssertNil(second.word)
        let audio = try await self.saveAudio(second.edit, acoustic: true)
        XCTAssertTrue(self.history.applyWordCorrection(entryID: second.edit.entryID,
            expectedText: "Open Zorbina",
            range: NSRange(location: 5, length: 7),
            replacement: "",
            profile: PrivateProfileStorage.current,
            isOriginal: true))
        self.now.addTimeInterval(9)
        self.advanceOnClockRead = 1
        let retracted = try await self.worker.retractHistoryApproval(second.edit)
        XCTAssertEqual(retracted?.id, audio.id)
        let clips = try await self.samples()
        XCTAssertEqual(clips.compactMap(\.originalAudioID), [original.id])
        XCTAssertEqual(self.worker.dictionaryEntries, [word.entry])
        XCTAssertEqual(self.replay("Zarbina"), "Zorbina")
    }

    func testVoiceConfirmationAfterTransferKeepsItsOwnClipClockOnly() async throws {
        await Worker.prepareSpellingLookup()
        let first = try self.confirmSpelling(self.add("Open Zarbina"))
        let word = try XCTUnwrap(first.word)
        _ = try await self.saveAudio(first.edit)
        self.now.addTimeInterval(590)
        let second = try self.confirmSpelling(self.add("Open Zarbina"))
        XCTAssertNil(second.word)
        self.now.addTimeInterval(2)
        _ = try self.edit(first.edit.entryID, "Zorbina", "")
        let before = try await self.samples()
        XCTAssertTrue(before.isEmpty)
        XCTAssertTrue(self.worker.ownsHistoryApproval(second.edit))
        self.now.addTimeInterval(3)
        let audio = try await self.saveAudio(second.edit, acoustic: true)
        self.now.addTimeInterval(5)
        XCTAssertFalse(self.worker.ownsHistoryApproval(first.edit))
        XCTAssertTrue(self.worker.ownsHistoryApproval(second.edit))
        XCTAssertNil(audio.addedTrigger)
        _ = try self.edit(second.edit.entryID, "Zorbina", "")
        let clips = try await self.samples()
        XCTAssertTrue(clips.isEmpty)
        XCTAssertEqual(self.worker.dictionaryEntries, [word.entry])
        XCTAssertEqual(self.replay("Zarbina"), "Zorbina")
    }

    func testExpiredSaveInAnOpenNoticeDoesNotClaimUndoOrChangeRepeatedText() async throws {
        await Worker.prepareSpellingLookup()
        let receipt = try self.field("пиччи", "Pichi")
        var callbacks = 0
        self.panel.showSavedCorrection(receipt) { finish in
            callbacks += 1
            finish(true)
        }
        self.panel.setRepeated(receiptID: receipt.id)
        self.panel.setArchiveWarning("Fixture warning", receiptID: receipt.id)
        let row = try XCTUnwrap(self.panel.presentedSessions.first)
        self.now.addTimeInterval(600)
        row.undoSavedCorrection()
        let limit = ContinuousClock.now.advanced(by: .seconds(3))
        while row.isUndoingSavedCorrection, ContinuousClock.now < limit { await Task.yield() }
        XCTAssertFalse(row.isUndoingSavedCorrection)
        XCTAssertFalse(row.canUndo)
        XCTAssertFalse(row.didUndoSavedCorrection)
        XCTAssertFalse(row.isSaveUndone)
        XCTAssertFalse(row.hasError, "Keep the Done button available.")
        XCTAssertEqual(row.ownOutcome, "Undo expired. Open the dictionary to edit this word.")
        row.undoSavedCorrection()
        XCTAssertEqual(callbacks, 0)
        XCTAssertEqual(self.worker.dictionaryEntries, [receipt.entry])
        XCTAssertEqual(self.replay("пиччи"), "Pichi")
    }

    func testExpiredReceiptCannotDeleteAudioAfterAnotherSavePrunesWordReceipts() async throws {
        await Worker.prepareSpellingLookup()
        let original = try self.confirmSpelling(self.add("Open Zarbina"))
        let word = try XCTUnwrap(original.word)
        let receipt = try await self.saveAudio(original.edit)
        let before = try await self.samples()
        XCTAssertEqual(before.compactMap(\.originalAudioID), [receipt.id])
        self.now.addTimeInterval(601)
        let next = try self.field("пиччи", "Pichi")
        let removed = try await self.worker.undoSavedCorrection(receipt)
        XCTAssertFalse(removed)
        let after = try await self.samples()
        XCTAssertEqual(after, before)
        XCTAssertEqual(self.worker.dictionaryEntries, [word.entry, next.entry])
    }

    func testEarlierAndLaterApprovalsUseOneInstantWhenUndoCrossesExpiry() async throws {
        let candidate = AutomaticDictionaryCorrectionCandidate(heardText: "Ownrship", correctedText: "OwnershipRenewalE2E")
        func confirm() throws -> Worker.SavedCorrection {
            try XCTUnwrap(self.worker.saveCorrectionWithoutAudio(candidate: candidate, evidenceID: UUID(), isValid: { true }))
        }
        let first = try confirm()
        self.now.addTimeInterval(1)
        _ = try confirm()
        self.now.addTimeInterval(598)
        let latest = try confirm()
        let retired = try await self.worker.undoSavedCorrection(latest)
        XCTAssertTrue(retired)
        self.advanceOnClockRead = 2
        _ = try await self.worker.undoSavedCorrection(first)
        XCTAssertEqual(self.worker.dictionaryEntries, [first.entry])
    }

    func testExpiredApprovalCannotDeleteAWordAfterNewerConfirmationIsUndone() async throws {
        let candidate = AutomaticDictionaryCorrectionCandidate(heardText: "Ownrship", correctedText: "OwnershipRenewalE2E")
        func confirm() throws -> Worker.SavedCorrection {
            try XCTUnwrap(self.worker.saveCorrectionWithoutAudio(candidate: candidate, evidenceID: UUID(), isValid: { true }))
        }
        let first = try confirm()
        self.now.addTimeInterval(1)
        _ = try confirm()
        self.now.addTimeInterval(598)
        let latest = try confirm()
        let retired = try await self.worker.undoSavedCorrection(latest)
        XCTAssertTrue(retired)
        XCTAssertEqual(self.worker.dictionaryEntries, [first.entry])
        self.now.addTimeInterval(2)
        let stale = try await self.worker.undoSavedCorrection(first)
        XCTAssertFalse(stale)
        XCTAssertEqual(self.worker.dictionaryEntries, [first.entry])
    }

    func testNextBareWordCanBeUndoneAtExpiryWithoutAnUnrelatedSave() async throws {
        let candidate = AutomaticDictionaryCorrectionCandidate(heardText: "Ownrship", correctedText: "OwnershipRenewalE2E")
        let first = try XCTUnwrap(self.worker.saveCorrectionWithoutAudio(candidate: candidate, evidenceID: UUID(), isValid: { true }))
        self.now.addTimeInterval(599)
        let current = try XCTUnwrap(self.worker.saveCorrectionWithoutAudio(candidate: candidate, evidenceID: UUID(), isValid: { true }))
        XCTAssertNotEqual(first.id, current.id)
        XCTAssertTrue(current.createdEntry)
        XCTAssertTrue(current.entry.triggers.isEmpty)
        self.now.addTimeInterval(1)
        let reverted = try await self.worker.undoSavedCorrection(current)
        XCTAssertTrue(reverted)
        XCTAssertTrue(self.worker.dictionaryEntries.isEmpty)
    }

    func testDuplicateRequestDoesNotReopenTheDeletionWindow() async throws {
        let candidate = AutomaticDictionaryCorrectionCandidate(heardText: "Ownrship", correctedText: "OwnershipRenewalE2E")
        let request = UUID()
        let first = try XCTUnwrap(self.worker.saveCorrectionWithoutAudio(candidate: candidate, evidenceID: request, isValid: { true }))
        self.now.addTimeInterval(599)
        let repeated = try XCTUnwrap(self.worker.saveCorrectionWithoutAudio(candidate: candidate, evidenceID: request, isValid: { true }))
        self.now.addTimeInterval(1)
        _ = try await self.worker.undoSavedCorrection(repeated)
        XCTAssertEqual(self.worker.dictionaryEntries, [first.entry])
    }

    func testWordOnlyConfirmationCannotExtendDeletionOfAnEarlierSpelling() async throws {
        await Worker.prepareSpellingLookup()
        let first = try self.field("пиччи", "Pichi")
        XCTAssertEqual(first.addedTrigger, "пиччи")
        self.now.addTimeInterval(599)
        let fresh = try XCTUnwrap(self.worker.saveCorrectionWithoutAudio(
            candidate: .init(heardText: "пиччи", correctedText: "Pichi"),
            evidenceID: UUID(),
            isValid: { true }))
        XCTAssertEqual(fresh.entry, first.entry)
        self.now.addTimeInterval(2)
        let another = try self.field("Zarbina", "Zorbina")
        let undone = try await self.worker.undoSavedCorrection(fresh)
        XCTAssertTrue(undone)
        XCTAssertEqual(self.worker.dictionaryEntries, [first.entry, another.entry])
        XCTAssertEqual(self.replay("пиччи"), "Pichi")
    }

    func testNewSpellingDoesNotExtendTheOriginalEntryDeletionRight() async throws {
        await Worker.prepareSpellingLookup()
        let first = try self.field("пиччи", "Pichi")
        XCTAssertTrue(first.createdEntry)
        self.now.addTimeInterval(599)
        let second = try self.field("Pichhii", "Pichi")
        XCTAssertEqual(second.addedTrigger, "Pichhii")
        XCTAssertEqual(first.entry.id, second.entry.id)
        self.now.addTimeInterval(1)
        let another = try self.field("Zarbina", "Zorbina")
        let reverted = try await self.worker.undoSavedCorrection(second)
        XCTAssertTrue(reverted)
        XCTAssertEqual(self.worker.dictionaryEntries, [first.entry, another.entry])
        XCTAssertEqual(self.replay("пиччи Pichhii"), "Pichi Pichhii")
    }

    func testManualRemovalOfBothSamplesDoesNotGiveTheReplayTheTransferredSpelling() async throws {
        try await self.removeBothSamples(firstOwnerFirst: true)
    }

    func testManualRemovalOfTheConfirmingSamplePreventsLaterTransferToIt() async throws {
        try await self.removeBothSamples(firstOwnerFirst: false)
    }

    private func removeBothSamples(firstOwnerFirst: Bool) async throws {
        await Worker.prepareSpellingLookup()
        let first = try self.confirmSpelling(self.add("Open Zarbina"))
        let word = try XCTUnwrap(first.word)
        XCTAssertEqual(word.addedTrigger, "Zarbina")
        let original = try await self.saveAudio(first.edit)
        let second = try self.confirmSpelling(self.add("Open Zarbina"))
        XCTAssertNil(second.word)
        let confirmation = try await self.saveAudio(second.edit)
        XCTAssertNil(confirmation.addedTrigger)
        let profiles = await self.store.allProfiles()
        let captures = profiles.flatMap(\.enrollments)
        XCTAssertEqual(captures.count, 2)
        let owners = [(first.edit, original), (second.edit, confirmation)]
        for index in firstOwnerFirst ? [0, 1] : [1, 0] {
            let (edit, saved) = owners[index]
            XCTAssertTrue(self.worker.ownsHistoryApproval(edit))
            let capture = try XCTUnwrap(captures.first { $0.originalAudioID == saved.id })
            try await self.worker.removeSavedSample(capture, dictionaryEntryID: word.entry.id, expectedProfileLabel: word.entry.replacement)
            XCTAssertFalse(self.worker.ownsHistoryApproval(edit))
            XCTAssertEqual(self.replay("Zarbina"), "Zorbina")
        }
        let empty = await self.store.allProfiles()
        XCTAssertTrue(empty.isEmpty)
        XCTAssertFalse(self.worker.ownsHistoryApproval(second.edit))
        let replay = try await self.saveAudio(second.edit)
        XCTAssertEqual(replay.id, confirmation.id)
        XCTAssertNil(replay.addedTrigger)
        for stale in [word, original, confirmation] {
            let undone = try await self.worker.undoSavedCorrection(stale)
            XCTAssertFalse(undone)
        }
        let beforeUndo = await self.store.allProfiles()
        XCTAssertEqual(beforeUndo.flatMap(\.enrollments).compactMap(\.originalAudioID), [replay.id])
        let undone = try await self.worker.undoSavedCorrection(replay)
        XCTAssertTrue(undone)
        let afterUndo = await self.store.allProfiles()
        XCTAssertTrue(afterUndo.isEmpty)
        XCTAssertEqual(self.worker.dictionaryEntries, [word.entry])
        XCTAssertEqual(self.replay("Zarbina"), "Zorbina")
    }

    func testRemovingIndependentHistoryApprovalsRetiresOnlyTheirOwnAudioInEitherOrder() async throws {
        await Worker.prepareSpellingLookup()
        for (order, together) in [([0, 1], false), ([1, 0], false), ([0, 1], true), ([1, 0], true)] {
            let rows = [self.add("Open Zarbina"), self.add("Open Zarbina")]
            var ids: [UUID] = []
            for (index, id) in rows.enumerated() {
                let (edit, word) = try self.confirmSpelling(id)
                XCTAssertEqual(word != nil, index == 0)
                let saved = try await self.saveAudio(edit)
                ids.append(saved.id)
            }
            let all = await self.store.allProfiles()
            XCTAssertEqual(Set(all.flatMap(\.enrollments).compactMap(\.originalAudioID)), Set(ids))
            _ = try self.edit(rows[order[0]], "Zorbina", "")
            if !together {
                await self.worker.finishHistoryEdits()
                let remaining = await self.store.allProfiles()
                XCTAssertEqual(remaining.flatMap(\.enrollments).compactMap(\.originalAudioID), [ids[order[1]]])
                XCTAssertEqual(self.replay("Zarbina"), "Zorbina")
            }
            _ = try self.edit(rows[order[1]], "Zorbina", "")
            await self.worker.finishHistoryEdits()
            let last = await self.store.allProfiles()
            XCTAssertTrue(last.isEmpty)
            XCTAssertTrue(self.worker.dictionaryEntries.isEmpty)
        }
    }

    func testRetractionLeavesLaterManualEditsAndExpiredApprovalsAlone() async throws {
        let id = self.add("Open Zarbina")
        XCTAssertTrue(try self.edit(id, "Zarbina", "Zorbina"))
        await self.worker.finishHistoryEdits()
        var manual = try XCTUnwrap(self.worker.dictionaryEntries.first)
        manual.triggers.append("external")
        self.settings.customDictionaryEntries = [manual]
        _ = try self.edit(id, "Zorbina", "")
        await self.worker.finishHistoryEdits()
        XCTAssertEqual(self.worker.dictionaryEntries, [manual])
        let next = self.add("Open Pichhii")
        XCTAssertTrue(try self.edit(next, "Pichhii", "Pichi"))
        await self.worker.finishHistoryEdits()
        self.now.addTimeInterval(601)
        _ = try self.edit(next, "Pichi", "")
        await self.worker.finishHistoryEdits()
        XCTAssertEqual(self.replay("Pichhii"), "Pichi")
    }

    func testHistoryUndoOwnsOnlyTheAddedTriggerAndItsSampleEvenWhenTheDecoderDisagrees() async throws {
        await Worker.prepareSpellingLookup()
        let entry = Entry(triggers: ["existing"], replacement: "Pichi")
        self.settings.customDictionaryEntries = [entry]
        let model = "synthetic", request = UUID()
        let sample = HistoryDictionaryAudioLearningService.sampleID(for: request, modelKey: model)
        let edit = Worker.HistoryEdit(entryID: UUID(), original: NSRange(location: 0, length: 7), approvalID: UUID(), requestID: request)
        let word = try XCTUnwrap(self.worker.saveCorrectionWithoutAudio(candidate: .init(heardText: "Pichhii", correctedText: "Pichi"),
            evidenceID: sample,
            learnSpelling: true,
            history: edit,
            isValid: { true }))
        let evidence = DictionaryLearningAudioEvidence(recordingID: UUID(),
            modelKey: model,
            observedText: "different",
            sourceWordRange: 0..<1,
            sourceSampleRange: 0..<3,
            focalSampleRange: 1..<3,
            samples: [0, 0.25, -0.25])
        let completed = expectation(description: "Saved audio")
        var combined: Worker.SavedCorrection?
        XCTAssertTrue(self.worker.enqueue(entry: word.entry,
            evidenceID: request,
            isValid: { true },
            didPersist: { combined = $0; completed.fulfill() },
            prepare: { evidence }))
        await fulfillment(of: [completed], timeout: 3)
        let receipt = try XCTUnwrap(combined)
        XCTAssertEqual(receipt.id, sample)
        XCTAssertTrue(receipt.audioWasSaved)
        XCTAssertEqual(receipt.heardText, "Pichhii")
        XCTAssertEqual(receipt.addedTrigger, "Pichhii")
        XCTAssertEqual(self.replay("different Pichhii"), "different Pichi")
        let before = await self.store.allProfiles()
        XCTAssertEqual(before.flatMap(\.enrollments).compactMap(\.originalAudioID), [sample])
        let removed = try await self.worker.undoSavedCorrection(receipt)
        XCTAssertTrue(removed)
        let after = await self.store.allProfiles()
        XCTAssertTrue(after.isEmpty)
        XCTAssertEqual(self.worker.dictionaryEntries, [entry])
    }

    func testDeletedPriorApprovalAndRepeatedOrdinaryWordDoNotGrantPermission() async throws {
        let entry = Entry(triggers: ["existing"], replacement: "Pichhii")
        self.settings.customDictionaryEntries = [entry]
        XCTAssertTrue(try self.edit(self.add("Zarbina"), "Zarbina", "Pichhii"))
        await self.worker.finishHistoryEdits()
        self.history.restore(from: [])
        XCTAssertTrue(try self.edit(self.add("Zarbina"), "Zarbina", "Pichhii"))
        await self.worker.finishHistoryEdits()
        for _ in 0..<2 {
            XCTAssertTrue(try self.field("Monday", "Pichhii").protectedSpelling)
        }
        XCTAssertEqual(self.worker.dictionaryEntries, [entry])
    }

    func testTwoCompetingExplicitTargetsPreventAnAmbiguousRule() async throws {
        await Worker.prepareSpellingLookup()
        let entries = [Entry(triggers: [], replacement: "Pichhii"), Entry(triggers: [], replacement: "Qqtemix")]
        self.settings.customDictionaryEntries = entries
        for target in [entries[0], entries[1], entries[0]] {
            XCTAssertNil(try self.field("Zarbina", target.replacement).addedTrigger)
        }
        XCTAssertEqual(self.worker.dictionaryEntries, entries)
    }

    func testDisabledRetiredAndSupersededEditsDoNotLearn() async throws {
        self.settings.automaticDictionaryLearningEnabled = false
        XCTAssertFalse(try self.edit(self.add("Zarbina"), "Zarbina", "Zorbina"))
        self.settings.automaticDictionaryLearningEnabled = true
        let id = self.add("Zarbina")
        XCTAssertTrue(try self.edit(id, "Zarbina", "Zorbina"))
        self.settings.automaticDictionaryLearningEnabled = false
        await self.worker.finishHistoryEdits()
        XCTAssertTrue(self.worker.dictionaryEntries.isEmpty)
        self.settings.automaticDictionaryLearningEnabled = true
        let next = self.add("Zarbina")
        XCTAssertTrue(try self.edit(next, "Zarbina", "Zorbina"))
        self.history.restore(from: [])
        await self.worker.finishHistoryEdits()
        XCTAssertTrue(self.worker.dictionaryEntries.isEmpty)
        XCTAssertTrue(try self.edit(self.add("Zarbina"), "Zarbina", "Zorbina"))
        await self.worker.prepareForPrivateProfileTransition()
        XCTAssertTrue(self.worker.dictionaryEntries.isEmpty)
    }
}

extension ConfirmedDictionarySpellingTests {
    private final class HistoryRecognizer: TranscriptionProvider {
        let name = "Synthetic history"
        let isAvailable = true
        let isReady = true
        var key = "synthetic"
        var wordStart = 0.4
        var observed = "Zarbina"
        var alignment: DictionaryLearningAlignment?
        var pronunciationProfileModelKey: String? { self.key }

        func prepare(progressHandler: ((ModelPreparationProgress) -> Void)?) async throws {}
        func modelsExistOnDisk() -> Bool { true }
        func transcribe(_ samples: [Float]) async throws -> ASRTranscriptionResult {
            if let alignment {
                return ASRTranscriptionResult(text: alignment.originalText ?? "", dictionaryLearningAlignment: alignment)
            }
            let words = [ASRWordTiming(text: "Open", start: 0, end: 0.3),
                         ASRWordTiming(text: self.observed, start: self.wordStart, end: 0.9)]
            return ASRTranscriptionResult(text: "Open " + self.observed, dictionaryLearningAlignment: .init(modelKey: self.key, words: words))
        }
    }

    private func samples() async throws -> [PronunciationEnrollmentCapture] {
        await self.worker.finishHistoryEdits()
        let limit = ContinuousClock.now.advanced(by: .seconds(5))
        while self.worker.pendingCount > 0, ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(self.worker.pendingCount, 0)
        return await self.store.allProfiles().flatMap(\.enrollments)
    }

    private func install(_ recognizer: HistoryRecognizer, row: TranscriptionHistoryEntry) throws {
        let asr = AppServices.shared.asr
        let model = SettingsStore.shared.selectedSpeechModel
        let previous = asr.modelProvidersForTesting[model]
        self.restoreRecognizer = { asr.modelProvidersForTesting[model] = previous }
        asr.modelProvidersForTesting[model] = recognizer
        let recordings = DictationAudioHistoryStore.shared
        let audio = try recordings.save(snapshot: .init(samples: Array(repeating: 0.25, count: 16_000), sampleRate: 16_000, channels: 1),
            entryID: row.id,
            timestamp: row.timestamp,
            model: recognizer.name)
        self.history.restore(from: [row.replacingAudio(audio)])
        recordings.completePendingSave(fileName: audio.fileName)
    }

    private func correctRecording(_ recognizer: HistoryRecognizer, entry: Entry) async throws -> (UUID, PronunciationEnrollmentCapture) {
        self.settings.customDictionaryEntries = [entry]
        let text = "Open " + recognizer.observed
        let row = TranscriptionHistoryEntry(rawText: text, processedText: text, appName: "Fixture", windowTitle: "", wasAIProcessed: false)
        try self.install(recognizer, row: row)
        XCTAssertTrue(try self.edit(row.id, recognizer.observed, entry.replacement))
        let saved = try await self.samples()
        XCTAssertEqual(saved.count, 1)
        XCTAssertEqual(self.worker.dictionaryEntries, [entry])
        XCTAssertTrue(self.panel.presentedSessions.isEmpty)
        return (row.id, try XCTUnwrap(saved.first))
    }

    func testAcousticOnlyHistoryReversalKeepsIndependentSampleAndOtherModelReplay() async throws {
        let entry = Entry(triggers: ["existing"], replacement: "Pichhii")
        let recognizer = HistoryRecognizer()
        let (id, first) = try await self.correctRecording(recognizer, entry: entry)
        let other = try await self.saveAudio(.init(entryID: UUID(), original: NSRange(location: 5, length: 7), approvalID: UUID(), requestID: UUID()))
        recognizer.key = "synthetic-other"
        XCTAssertEqual(self.service.enqueueSavedCorrection(entryID: id, fragmentIndex: 0, expectedSourceText: "Open Pichhii"), 1)
        let before = try await self.samples()
        let replay = try XCTUnwrap(before.first { $0.modelKey == recognizer.key })
        XCTAssertEqual(before.count, 3)
        XCTAssertTrue(before.contains(first))
        XCTAssertTrue(self.rejections.remember(entryID: entry.id, label: entry.replacement, heard: "Zarbina"))
        _ = try self.edit(id, "Pichhii", "Zarbina")
        let after = try await self.samples()
        XCTAssertEqual(Set(after.compactMap(\.originalAudioID)), [other.id, try XCTUnwrap(replay.originalAudioID)])
        XCTAssertEqual(self.history.entries.first?.sourceTranscriptText, "Open Zarbina")
        XCTAssertEqual(self.worker.dictionaryEntries, [entry])
        XCTAssertTrue(self.rejections.rejects(entryID: entry.id, label: entry.replacement, heard: "Zarbina"))
    }

    func testRecordingIntervalIgnoresPaddingAndRejectsInconsistentRanges() {
        func interval(_ context: Range<Int>, _ focal: Range<Int>) -> Range<Int>? {
            DictionaryLearningAudioEvidence(recordingID: UUID(),
                modelKey: "synthetic",
                observedText: "Zarbina",
                sourceWordRange: 0..<1,
                sourceSampleRange: context,
                focalSampleRange: focal,
                samples: [0, 0.25, -0.25]).sourceFocalRange
        }

        XCTAssertEqual(interval(40..<43, 1..<3), 41..<43)
        XCTAssertEqual(interval(41..<44, 0..<2), 41..<43)
        XCTAssertNil(interval(41..<44, 0..<4))
        XCTAssertNil(interval(41..<44, 0..<0))
        XCTAssertNil(interval(41..<44, -1..<2))
        XCTAssertNil(interval(40..<42, 0..<2))
        XCTAssertNil(interval(-1..<2, 0..<2))
        XCTAssertNil(interval((Int.max - 1)..<Int.max, 0..<3))
    }

    func testReplayingTheSameModelWithANewCutDoesNotTakeOverUndo() async throws {
        let entry = Entry(triggers: [], replacement: "Pichhii")
        let recognizer = HistoryRecognizer()
        let (id, first) = try await self.correctRecording(recognizer, entry: entry)
        recognizer.wordStart = 0.5
        XCTAssertEqual(self.service.enqueueSavedCorrection(entryID: id, fragmentIndex: 0, expectedSourceText: "Open Pichhii"), 1)
        let before = try await self.samples()
        XCTAssertEqual(before.count, 2)
        let other = try XCTUnwrap(before.first { $0.originalAudioID != first.originalAudioID })
        XCTAssertNotEqual(other.sourceFocalRange, first.sourceFocalRange)
        _ = try self.edit(id, "Pichhii", "Zarbina")
        let after = try await self.samples()
        XCTAssertEqual(after, [other])
        XCTAssertEqual(self.worker.dictionaryEntries, [entry])
    }

    func testAnotherWordOnlyReplacesTheApprovedCutOnTheSameRecording() async throws {
        let entry = Entry(triggers: [], replacement: "Pichhii")
        let other = Entry(triggers: [], replacement: "Qqtemix")
        let recognizer = HistoryRecognizer()
        let (id, first) = try await self.correctRecording(recognizer, entry: entry)
        recognizer.wordStart = 0.5
        XCTAssertEqual(self.service.enqueueSavedCorrection(entryID: id, fragmentIndex: 0, expectedSourceText: "Open Pichhii"), 1)
        let before = try await self.samples()
        XCTAssertEqual(before.count, 2)
        let replay = try XCTUnwrap(before.first { $0.originalAudioID != first.originalAudioID })
        XCTAssertNotEqual(replay.sourceFocalRange, first.sourceFocalRange)

        recognizer.wordStart = 0.4
        self.settings.customDictionaryEntries.append(other)
        XCTAssertTrue(try self.edit(id, entry.replacement, other.replacement))
        let after = try await self.samples()
        XCTAssertEqual(after.count, 2)
        let profiles = await self.store.allProfiles()
        XCTAssertEqual(profiles.first { $0.dictionaryEntryID == entry.id }?.enrollments, [replay])
        let replaced = try XCTUnwrap(profiles.first { $0.dictionaryEntryID == other.id }?.enrollments.first)
        XCTAssertEqual(replaced.sourceFocalRange, first.sourceFocalRange)
        XCTAssertNotEqual(replaced.originalAudioID, first.originalAudioID)
        XCTAssertEqual(self.worker.dictionaryEntries, [entry, other])
    }

    func testANewWordKeepsItsCutWhenTheOldOneIsUndoneAtAnyMoment() async throws {
        for turns in [0, 1, 2, 4, 8, 16, 32, nil] as [Int?] {
            let old = Entry(triggers: [], replacement: "Pichhii"), new = Entry(triggers: [], replacement: "Qqtemix")
            self.settings.customDictionaryEntries = [old, new]
            let evidence = DictionaryLearningAudioEvidence(recordingID: UUID(),
                modelKey: "synthetic",
                observedText: "Zarbina",
                sourceWordRange: 0..<1,
                sourceSampleRange: 0..<3,
                focalSampleRange: 1..<3,
                samples: [0, 0.25, -0.25])
            var saved: Worker.SavedCorrection?
            XCTAssertTrue(self.worker.enqueue(entry: old, evidenceID: UUID(), isValid: { true }, didPersist: { saved = $0 }, prepare: { evidence }))
            _ = try await self.samples()
            let receipt = try XCTUnwrap(saved)
            var undo: Task<Bool, Error>?
            XCTAssertTrue(self.worker.enqueue(entry: new, evidenceID: UUID(), isValid: { true }, prepare: {
                undo = Task { try await self.worker.undoSavedCorrection(receipt) }
                if let turns {
                    for _ in 0..<turns { await Task.yield() }
                } else {
                    _ = try await undo?.value
                }
                return evidence
            }))
            _ = try await self.samples()
            _ = try await undo?.value
            let owners = await self.store.allProfiles().filter { profile in
                profile.enrollments.contains { $0.sourceRecordingID == evidence.recordingID }
            }
            XCTAssertEqual(owners.map(\.dictionaryEntryID), [new.id], turns.map { "After \($0) turns" } ?? "After the whole undo")
        }
    }

    func testIdempotentReplayDoesNotExtendOwnershipOfAnExpiredClip() async throws {
        let entry = Entry(triggers: [], replacement: "Pichhii")
        let other = Entry(triggers: [], replacement: "Qqtemix")
        let (id, first) = try await self.correctRecording(HistoryRecognizer(), entry: entry)
        self.now.addTimeInterval(600)
        XCTAssertEqual(self.service.enqueueSavedCorrection(entryID: id, fragmentIndex: 0, expectedSourceText: "Open Pichhii"), 1)
        let before = try await self.samples()
        XCTAssertEqual(before, [first])
        self.settings.customDictionaryEntries.append(other)
        XCTAssertTrue(try self.edit(id, entry.replacement, other.replacement))
        let after = try await self.samples()
        XCTAssertEqual(after.count, 2)
        XCTAssertTrue(after.contains(first))
        let profiles = await self.store.allProfiles()
        XCTAssertEqual(profiles.first { $0.dictionaryEntryID == other.id }?.enrollments.count, 1)
        XCTAssertEqual(self.worker.dictionaryEntries, [entry, other])
    }

    func testNormalizedObservationCanBeRetractedWithoutLearningItsText() async throws {
        let entry = Entry(triggers: [], replacement: "Pichhii")
        let recognizer = HistoryRecognizer()
        recognizer.observed = "R&D"
        let (id, first) = try await self.correctRecording(recognizer, entry: entry)
        XCTAssertEqual(first.observedText, "R D")
        _ = try self.edit(id, entry.replacement, "")
        let kept = try await self.samples()
        XCTAssertTrue(kept.isEmpty)
        XCTAssertEqual(self.worker.dictionaryEntries, [entry])
        XCTAssertEqual(self.replay("R D"), "R D")
    }

    func testRetractionAtPublicationWaitsForTheExactAcousticReceipt() async throws {
        let entry = Entry(triggers: [], replacement: "Pichhii")
        self.settings.customDictionaryEntries = [entry]
        let request = UUID(), rowID = self.add("Open Zarbina")
        let range = NSRange(location: 5, length: 7)
        let profile = PrivateProfileStorage.current
        XCTAssertTrue(self.history.applyWordCorrection(entryID: rowID,
            expectedText: "Open Zarbina",
            range: range,
            replacement: entry.replacement,
            profile: profile,
            isOriginal: true,
            confirmationRange: range))
        let approved = try XCTUnwrap(self.history.entries.first)
        let approval = try XCTUnwrap(approved.sourceFragments.first?.correctionID)
        let edit = Worker.HistoryEdit(entryID: rowID, original: range, approvalID: approval, requestID: request, history: self.history)
        let evidence = DictionaryLearningAudioEvidence(recordingID: rowID,
            modelKey: "synthetic",
            observedText: "Zarbina",
            sourceWordRange: 1..<2,
            sourceSampleRange: 0..<3,
            focalSampleRange: 1..<3,
            samples: [0, 0.25, -0.25])
        var visited = false
        var persisted = false
        XCTAssertTrue(self.worker.enqueue(entry: entry,
            evidenceID: request,
            acousticEdit: edit,
            isValid: { true },
            publishTarget: {
                // The UI can reverse the correction while the admission still owns the disk write.
                visited = true
                // A stale range must not occupy the slot for the real retraction.
                let other = Worker.HistoryEdit(entryID: rowID,
                    original: NSRange(location: 0, length: 4),
                    approvalID: approval,
                    requestID: nil,
                    history: self.history)
                self.worker.enqueueRetraction(other) { XCTFail("A neighbour cannot retract this approval") }
                XCTAssertTrue(self.history.applyWordCorrection(entryID: rowID,
                    expectedText: "Open Pichhii",
                    range: range,
                    replacement: "Zarbina",
                    profile: profile,
                    isOriginal: true))
                self.service.retractReplacedApproval(previous: approved, range: range, profile: profile)
                self.worker.enqueueRetraction(edit) { XCTFail("Do not retract the same approval twice") }
                return .unchanged
            },
            didPersist: { _ in persisted = true },
            prepare: { evidence }))
        _ = try await self.samples()
        await self.worker.finishHistoryEdits()
        let kept = try await self.samples()
        XCTAssertTrue(visited)
        XCTAssertTrue(persisted)
        XCTAssertTrue(kept.isEmpty)
        XCTAssertEqual(self.worker.dictionaryEntries, [entry])
    }

    func testPublicationFailureHasNoAcousticApprovalToRetract() async throws {
        let entry = Entry(triggers: [], replacement: "Pichhii")
        self.settings.customDictionaryEntries = [entry]
        let row = self.add("Open Zarbina")
        let request = UUID()
        let edit = Worker.HistoryEdit(entryID: row,
            original: NSRange(location: 5, length: 7),
            approvalID: UUID(),
            requestID: request,
            history: self.history)
        let evidence = DictionaryLearningAudioEvidence(recordingID: row,
            modelKey: "synthetic",
            observedText: "Zarbina",
            sourceWordRange: 1..<2,
            sourceSampleRange: 0..<3,
            focalSampleRange: 1..<3,
            samples: [0, 0.25, -0.25])
        var visited = false
        XCTAssertTrue(self.worker.enqueue(entry: entry,
            evidenceID: request,
            acousticEdit: edit,
            isValid: { true },
            publishTarget: {
                visited = true
                self.worker.enqueueRetraction(edit) { XCTFail("A rejected save cannot own an acoustic receipt") }
                return .rejected
            },
            didPersist: { _ in XCTFail("The target was rejected") },
            prepare: { evidence }))
        let kept = try await self.samples()
        await self.worker.finishHistoryEdits()
        XCTAssertTrue(visited)
        XCTAssertFalse(self.worker.ownsHistoryApproval(edit))
        XCTAssertTrue(kept.isEmpty)
        XCTAssertEqual(self.worker.dictionaryEntries, [entry])
    }

    func testManualRemovalEndsAcousticHistoryOwnershipBeforeRelearning() async throws {
        let entry = Entry(triggers: ["Zarbina"], replacement: "Pichhii")
        let (id, first) = try await self.correctRecording(HistoryRecognizer(), entry: entry)
        try await self.worker.removeSavedSample(first, dictionaryEntryID: entry.id, expectedProfileLabel: entry.replacement)
        XCTAssertEqual(self.service.enqueueSavedCorrection(entryID: id, fragmentIndex: 0, expectedSourceText: "Open Pichhii"), 1)
        let replay = try await self.samples()
        XCTAssertEqual(replay.count, 1)
        XCTAssertNotEqual(replay.first?.originalAudioID, first.originalAudioID)
        _ = try self.edit(id, "Pichhii", "Zarbina")
        let after = try await self.samples()
        XCTAssertEqual(after, replay)
        XCTAssertEqual(self.worker.dictionaryEntries, [entry])
    }

    func testExpiredAcousticHistoryApprovalCannotRevokeTheSample() async throws {
        let entry = Entry(triggers: [], replacement: "Pichhii")
        let (id, first) = try await self.correctRecording(HistoryRecognizer(), entry: entry)
        let fragment = try XCTUnwrap(self.history.entries.first?.sourceFragments.first)
        let approval = try XCTUnwrap(fragment.correctionID)
        let range = try XCTUnwrap(fragment.originalRange)
        let edit = Worker.HistoryEdit(entryID: id, original: range, approvalID: approval, requestID: nil, history: self.history)
        self.now.addTimeInterval(599)
        XCTAssertTrue(self.worker.ownsHistoryApproval(edit))
        XCTAssertFalse(self.worker.ownsHistoryApproval(.init(entryID: id, original: range, approvalID: UUID(), requestID: nil)))
        self.now.addTimeInterval(1)
        XCTAssertFalse(self.worker.ownsHistoryApproval(edit))
        _ = try self.edit(id, "Pichhii", "Zarbina")
        let expired = try await self.samples()
        XCTAssertEqual(expired, [first])
        XCTAssertEqual(self.worker.dictionaryEntries, [entry])
    }

    func testDeletingTheRecordingDoesNotRevokeItsAcousticApproval() async throws {
        let entry = Entry(triggers: [], replacement: "Pichhii")
        let (id, first) = try await self.correctRecording(HistoryRecognizer(), entry: entry)
        let previous = try XCTUnwrap(self.history.entries.first)
        let range = try XCTUnwrap(previous.sourceFragments.first?.range)
        self.history.deleteEntry(id: id)
        self.service.retractReplacedApproval(previous: previous, range: range, profile: PrivateProfileStorage.current)
        let remaining = try await self.samples()
        XCTAssertEqual(remaining, [first])
        XCTAssertEqual(self.worker.dictionaryEntries, [entry])
    }
}

@MainActor
private struct NeighbouringCorrection {
    typealias Entry = SettingsStore.CustomDictionaryEntry
    let target = Entry(triggers: ["пиччи"], replacement: "Pichi")
    let neighbour = Entry(triggers: ["гит хаб"], replacement: "GitHub")
    let original = "открой гит хаб пить сейчас"
    let seed = PronunciationEnrollmentCapture(values: [0, 1], sourceFrameCount: 4, modelKey: "synthetic")

    var entries: [Entry] { [self.target, self.neighbour] }
    var trace: DictionaryReplacementTrace {
        var trace = DictionaryReplacementTrace(text: self.original)
        let text = DictionaryReplacementRule.applyToDictation(self.original,
            rules: DictionaryReplacementRule.compile(for: self.entries),
            onReplacement: { rule, range, _, label in
                trace.replace(range: range, entryID: rule.entryID, label: label, kind: .textRule)
            }, isRejected: { _, _, _ in false })
        XCTAssertEqual(text, "открой GitHub пить сейчас")
        XCTAssertEqual(trace.text, text)
        XCTAssertEqual(trace.replacements.count, 1)
        return trace
    }

    static func alignment(_ text: String) -> DictionaryLearningAlignment {
        let words = text.split(separator: " ").enumerated().map { index, word in
            ASRWordTiming(text: String(word), start: Double(index) / 8, end: (Double(index) + 0.75) / 8)
        }
        return .init(modelKey: "synthetic", words: words, originalText: text)
    }

    func seedDictionary(_ store: PronunciationDictionaryStore) async throws {
        try await store.upsert(dictionaryEntryID: self.target.id,
            label: self.target.replacement,
            modelKey: self.seed.modelKey,
            enrollments: [self.seed])
    }

    func check(_ samples: [PronunciationEnrollmentCapture]) throws {
        XCTAssertEqual(samples.count, 2)
        XCTAssertTrue(samples.contains(self.seed))
        let added = try XCTUnwrap(samples.first { $0.sourceRecordingID != nil })
        XCTAssertEqual(added.observedText, "пить")
        XCTAssertEqual(added.sourceFocalRange, 6_000..<7_500)
    }
}

extension PichiDictionaryCorrectionFlowTests {
    func testFieldLearnsOnlyTheCorrectedIntervalAfterDictionaryContractionAndCanUndo() async throws {
        let fixture = NeighbouringCorrection(), trace = fixture.trace
        SettingsStore.shared.customDictionaryEntries = fixture.entries
        let store = PronunciationDictionaryStore(fileURL: self.directory.appendingPathComponent("neighbour.json"))
        try await fixture.seedDictionary(store)
        let worker = DictionaryAudioLearningService(store: store,
            extract: { .init(values: [1, 0], sourceFrameCount: 4, modelKey: $0.modelKey) },
            canProcess: { true })
        let panel = DictionaryCorrectionOverlayController(audioLearning: worker, presentsPanel: false)
        let tracker = AutomaticDictionaryCorrectionTracker(editor: self.field, learning: worker, overlay: panel, schedule: self.clock.schedule)
        self.addTeardownBlock { @MainActor in
            await tracker.prepareForPrivateProfileTransition()
            panel.concealPrivatePresentation()
            await worker.prepareForPrivateProfileTransition()
        }
        let audio = try XCTUnwrap(DictionaryLearningRecording(alignment: NeighbouringCorrection.alignment(fixture.original),
            samples: Array(repeating: 0.25, count: 16_000)))
        self.field.value = trace.text
        self.field.selection = NSRange(location: trace.text.utf16.count, length: 0)
        tracker.beginObservingInsertion(trace.text, targetPID: nil, learningRecording: audio, dictionaryReplacements: trace.replacements)
        self.field.value = "открой GitHub Pichi сейчас"
        self.field.selection = NSRange(location: "открой GitHub Pichi".utf16.count, length: 0)
        tracker.observe(self.field.snapshot())
        self.clock.advance(.seconds(3))
        await tracker.settleCorrections()
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while worker.pendingCount > 0, ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertEqual(worker.pendingCount, 0)
        XCTAssertEqual(self.entries, fixture.entries)
        XCTAssertEqual(panel.presentedSessions.count, 1)
        let receipt = try XCTUnwrap(panel.presentedSessions.first?.savedCorrection)
        XCTAssertTrue(receipt.protectedSpelling)
        XCTAssertTrue(receipt.audioWasSaved)
        let before = await store.allProfiles()
        try fixture.check(before.flatMap(\.enrollments))
        let undone = try await worker.undoSavedCorrection(receipt)
        XCTAssertTrue(undone)
        let after = await store.allProfiles()
        XCTAssertEqual(after.flatMap(\.enrollments), [fixture.seed])
        XCTAssertEqual(self.entries, fixture.entries)
    }
}

extension ConfirmedDictionarySpellingTests {
    func testHistoryLearnsOnlyTheCorrectedIntervalAfterDictionaryContractionAndCanUndo() async throws {
        let fixture = NeighbouringCorrection(), trace = fixture.trace
        self.settings.customDictionaryEntries = fixture.entries
        try await fixture.seedDictionary(self.store)
        let recognizer = HistoryRecognizer()
        recognizer.alignment = NeighbouringCorrection.alignment(fixture.original)
        let row = TranscriptionHistoryEntry(rawText: trace.text, processedText: trace.text, appName: "Fixture", windowTitle: "", wasAIProcessed: false, dictionaryReplacements: trace.replacements)
        try self.install(recognizer, row: row)
        XCTAssertTrue(try self.edit(row.id, "пить", "Pichi"))
        let before = try await self.samples()
        XCTAssertEqual(self.history.entries.first?.sourceTranscriptText, "открой GitHub Pichi сейчас")
        XCTAssertEqual(self.worker.dictionaryEntries, fixture.entries)
        XCTAssertEqual(self.replay("Время пить воду"), "Время пить воду")
        try fixture.check(before)
        _ = try self.edit(row.id, "Pichi", "пить")
        let after = try await self.samples()
        XCTAssertEqual(after, [fixture.seed])
        XCTAssertEqual(self.history.entries.first?.sourceTranscriptText, trace.text)
        XCTAssertEqual(self.worker.dictionaryEntries, fixture.entries)
    }

    func testHistoryEnrichmentRequiresIntactNonoverlappingNeighboursAndTheSameWords() async throws {
        let recognizer = HistoryRecognizer()
        let original = "открой ви эс код пить ай ти"
        let text = "👩‍💻 открой VSCode пить IT"
        let left = DictionaryHistoryReplacement(id: UUID(), entryID: UUID(), label: "VSCode", heard: "ви эс код", location: (text as NSString).range(of: "VSCode").location, length: 6, kind: .textRule)
        let right = DictionaryHistoryReplacement(id: UUID(), entryID: UUID(), label: "IT", heard: "ай ти", location: (text as NSString).range(of: "IT").location, length: 2, kind: .acoustic)
        let id = UUID()
        try self.install(recognizer, row: .init(id: id, rawText: text, processedText: text, appName: "", windowTitle: "", wasAIProcessed: false))
        let audio = try XCTUnwrap(self.history.entries.first?.audio)
        func enrich(_ hits: [DictionaryHistoryReplacement], delivered: String = text, decode: String = original) async throws -> DictionaryLearningAudioEvidence? {
            recognizer.alignment = NeighbouringCorrection.alignment(decode)
            let row = TranscriptionHistoryEntry(id: id, rawText: delivered, processedText: delivered, appName: "", windowTitle: "", wasAIProcessed: false, audio: audio, dictionaryReplacements: hits)
            self.history.restore(from: [row])
            let range = (delivered as NSString).range(of: "пить")
            let selection = try XCTUnwrap(DictionaryHistoryWordSelection(entryID: id, sourceText: delivered, range: range, isOriginal: true))
            let candidate = AutomaticDictionaryCorrectionCandidate(heardText: "пить", correctedText: "Pichi", sourceUTF16Range: range)
            let result = await self.service.enrich(candidate: candidate, selection: selection)
            return result.audioEvidence
        }

        let valid = try await enrich([right, left])
        XCTAssertEqual(valid?.sourceWordRange, 4..<5)
        XCTAssertEqual(valid?.sourceFocalRange, 8_000..<9_500)
        XCTAssertEqual(valid?.observedText, "пить")
        let overlap = DictionaryHistoryReplacement(id: UUID(), entryID: UUID(), label: "Code", heard: "код", location: left.location + 2, length: 4, kind: .textRule)
        var stale = left
        stale.location -= 1
        for hits in [[], [stale, right], [left, right, overlap], [left], [right]] {
            let rejected = try await enrich(hits)
            XCTAssertNil(rejected)
        }
        let repeated = try await enrich([left, right], delivered: text + " пить", decode: original + " пить")
        XCTAssertEqual(repeated?.sourceWordRange, 4..<5, "Word for word, the order alone tells the first from the second.")
        let changed = try await enrich([left, right], decode: "открой ви эс код петь ай ти")
        XCTAssertNil(changed)
        let unrelated = try await enrich([left, right], decode: "закрой ви эс код пить ай ти")
        XCTAssertNil(unrelated)
    }
}
#endif
