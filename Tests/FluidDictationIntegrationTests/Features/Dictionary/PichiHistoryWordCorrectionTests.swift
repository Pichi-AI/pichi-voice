@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Pichi: a word corrected by hand in the history changes every shown text of that entry, keeps what the model
/// recognized, and survives a restart. Moved from the standalone history probe when the parent folded it into XCTest.
@MainActor
final class PichiHistoryWordCorrectionTests: XCTestCase {
    /// One test can open several scenes, reload through a second connection or reuse a writer across stores.
    @MainActor
    final class HistoryDatabases {
        private struct Connection {
            let queue: DispatchQueue
            weak var writer: TranscriptionHistoryWriter?
        }

        private var connections: [Connection] = []
        private var stores: [TranscriptionHistoryStore] = []

        func makeWriter(defaults: UserDefaults, url: URL) -> TranscriptionHistoryWriter {
            let queue = DispatchQueue(label: "test.dictionary.history", qos: .utility)
            let writer = TranscriptionHistoryWriter(defaults: defaults, url: url, queue: queue)
            self.connections.append(Connection(queue: queue, writer: writer))
            return writer
        }

        func makeStore(writer: TranscriptionHistoryWriter, audioStore: DictationAudioHistoryStore? = nil) -> TranscriptionHistoryStore {
            let store = TranscriptionHistoryStore(writer: writer, audioStore: audioStore, removeDictionaryEvidence: { _ in })
            self.stores.append(store)
            return store
        }

        func removeDirectory(_ root: URL) async throws {
            // A correction without a history row may never create its directory.
            guard !self.connections.isEmpty || FileManager.default.fileExists(atPath: root.path) else { return }
            var readyToRemove = true
            while let store = self.stores.popLast() {
                await store.finishPendingWrites()
                do {
                    try await store.prepareForProfileTransition()
                } catch {
                    XCTFail("Could not finish history in \(root.lastPathComponent): \(error)")
                    readyToRemove = false
                }
            }
            // load() and drain() resume inside a block that still owns the writer. Join its return, too.
            while let connection = self.connections.popLast() {
                await withCheckedContinuation { done in
                    connection.queue.async { done.resume() }
                }
                if connection.writer != nil {
                    XCTFail("History writer retained before removing \(root.lastPathComponent)")
                    readyToRemove = false
                }
            }
            if readyToRemove { try FileManager.default.removeItem(at: root) }
        }
    }

    private var root: URL!
    private var defaults: UserDefaults!
    private var url: URL!
    private let databases = HistoryDatabases()
    private var store: TranscriptionHistoryStore!
    private let audio = DictationAudioMetadata(fileName: "test.wav", durationMilliseconds: 1000, byteCount: 32_000,
        sampleRate: 16_000, channels: 1, model: "synthetic")
    private let laterAudio = DictationAudioMetadata(fileName: "later.wav", durationMilliseconds: 2000, byteCount: 64_000,
        sampleRate: 16_000, channels: 1, model: "synthetic")
    private var profile: PrivateProfileSnapshot { PrivateProfileStorage.current }

    override func setUp() async throws {
        try await super.setUp()
        self.root = FileManager.default.temporaryDirectory.appendingPathComponent("pichi-word-corrections-\(UUID())")
        try FileManager.default.createDirectory(at: self.root, withIntermediateDirectories: true)
        let suiteName = "PichiHistoryWordCorrectionTests.\(UUID().uuidString)"
        self.addTeardownBlock { @MainActor [self] in
            defer { self.defaults?.removePersistentDomain(forName: suiteName) }
            self.store = nil
            try await self.databases.removeDirectory(self.root)
        }
        self.defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        self.url = self.root.appendingPathComponent("word-corrections.sqlite3")
        let writer = self.databases.makeWriter(defaults: self.defaults, url: self.url)
        self.store = self.databases.makeStore(writer: writer)
        try await self.store.waitUntilLoaded()
    }

    private func reload() async throws -> [TranscriptionHistoryEntry] {
        try await self.databases.makeWriter(defaults: self.defaults, url: self.url).load()
    }

    func testWordCorrectionKeepsIdentityModelBytesAndSearch() async throws {
        let original = TranscriptionHistoryEntry(timestamp: Date(timeIntervalSince1970: 500),
            rawText: "Model ASR bytes", processedText: "Ёжик 🦔 Pech Voice и Pech Voice.",
            appName: "Synthetic", windowTitle: "Synthetic window", wasAIProcessed: true,
            processingModel: "synthetic-ai", transcriptionDurationMilliseconds: 37,
            parakeetProcessingDurationMilliseconds: 25, aiProcessingDurationMilliseconds: 40,
            aiTokensPerSecond: 120, aiProcessingError: "retained diagnostic", audio: self.audio,
            isStarred: true)
        self.store.restore(from: [original])
        let before = self.store.entries[0]
        let displayed = before.clipboardText!
        let lastWord = (displayed as NSString).range(of: "Pech", options: .backwards)
        XCTAssertTrue(self.store.applyWordCorrection(entryID: original.id, expectedText: displayed,
            range: lastWord, replacement: "Pichi", profile: self.profile))
        let first = self.store.entries[0]
        XCTAssertTrue(first.processedText == "Ёжик 🦔 Pichi Voice и Pichi Voice.", "All identical complete terms change in the same final text")
        XCTAssertTrue(first.rawText == original.rawText && first.originalProcessedText == original.processedText,
            "Original ASR and model output remain exact")
        XCTAssertTrue(first.id == original.id && first.timestamp == original.timestamp && first.audio == original.audio && first.isStarred,
            "Manual edits retain identity, chronology, audio and star")
        XCTAssertTrue(first.processingModel == original.processingModel && first.wasAIProcessed == original.wasAIProcessed &&
            first.aiProcessingError == original.aiProcessingError && first.aiTokensPerSecond == original.aiTokensPerSecond &&
            first.transcriptionDurationMilliseconds == original.transcriptionDurationMilliseconds &&
            first.parakeetProcessingDurationMilliseconds == original.parakeetProcessingDurationMilliseconds &&
            first.aiProcessingDurationMilliseconds == original.aiProcessingDurationMilliseconds,
            "Manual edits do not rewrite inference provenance")
        XCTAssertTrue(first.characterCount == first.processedText.count && first.previewText == first.processedText &&
            first.clipboardText == first.processedText, "Every display/copy path uses corrected final text")
        XCTAssertTrue(first.searchRecord.revision > before.searchRecord.revision && first.searchRecord.text.contains("Pichi Voice"),
            "A correction advances the existing search revision")
        XCTAssertTrue(self.store.search(query: "Pichi").map(\.id) == [original.id], "Corrected text is searchable")
        XCTAssertTrue(!self.store.applyWordCorrection(entryID: original.id, expectedText: displayed,
            range: lastWord, replacement: "Stale", profile: self.profile), "Stale text cannot change a newer correction")
        let firstWord = (first.processedText as NSString).range(of: "Voice")
        XCTAssertTrue(self.store.applyWordCorrection(entryID: original.id, expectedText: first.processedText,
            range: firstWord, replacement: "Audio", profile: self.profile))
        let second = self.store.entries[0]
        XCTAssertTrue(second.originalProcessedText == original.processedText && second.searchRecord.revision > first.searchRecord.revision,
            "Later edits preserve the first model bytes and advance revision again")
        let emoji = (second.processedText as NSString).range(of: "🦔")
        for invalid in [NSRange(location: NSNotFound, length: 1), NSRange(location: -1, length: 1),
                        NSRange(location: Int.max - 1, length: Int.max - 1),
                        NSRange(location: emoji.location, length: 1)] {
            XCTAssertTrue(!self.store.applyWordCorrection(entryID: original.id, expectedText: second.processedText,
                range: invalid, replacement: "invalid", profile: self.profile), "Malformed UTF16 ranges are rejected")
        }
        XCTAssertTrue(!self.store.applyWordCorrection(entryID: original.id, expectedText: second.processedText,
            range: NSRange(location: 0, length: 1), replacement: "bad\nline", profile: self.profile), "Word edits cannot inject control characters")
        XCTAssertTrue(!self.store.applyWordCorrection(entryID: original.id, expectedText: second.processedText,
            range: NSRange(location: 0, length: second.processedText.utf16.count), replacement: "", profile: self.profile),
            "Empty final text cannot silently fall back to the uncorrected raw text")
        XCTAssertTrue(self.store.entries[0] == second, "Rejected edits leave all metadata unchanged")
        self.store.attachAudio(self.laterAudio, to: original.id)
        let attached = self.store.entries[0]
        XCTAssertTrue(attached.originalProcessedText == original.processedText && attached.processedText == second.processedText,
            "Later audio metadata updates preserve manual corrections")
        await self.store.finishPendingWrites()
        let reloaded = try await self.reload()
        XCTAssertTrue(reloaded == self.store.entries, "Edited text and exact original output survive SQLite reload")
        let backup = try JSONDecoder().decode([TranscriptionHistoryEntry].self, from: JSONEncoder().encode(self.store.makeBackupPayload()))
        XCTAssertTrue(backup == self.store.entries, "Backup export keeps both current final and original model output")
        var legacy = try JSONSerialization.jsonObject(with: JSONEncoder().encode(original)) as! [String: Any]
        legacy.removeValue(forKey: "originalProcessedText")
        let legacyEntry = try JSONDecoder().decode(TranscriptionHistoryEntry.self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertTrue(legacyEntry.originalProcessedText == nil && legacyEntry == original, "Legacy entries decode without a manual correction field")
    }

    func testSourceCorrectionsChangeTheFinalTextAndKeepTheRecognizedBytes() async throws {
        let sourceOriginal = TranscriptionHistoryEntry(rawText: "Ёжик 🦔 Pech и Pech.",
            processedText: "AI formatted result.", appName: "Synthetic", windowTitle: "Synthetic", wasAIProcessed: true, audio: self.audio)
        self.store.restore(from: [sourceOriginal])
        let sourceRange = (sourceOriginal.rawText as NSString).range(of: "Pech", options: .backwards)
        XCTAssertTrue(self.store.applyWordCorrection(entryID: sourceOriginal.id, expectedText: sourceOriginal.rawText,
            range: sourceRange, replacement: "Pichi", profile: self.profile, isOriginal: true))
        let sourceEdited = self.store.entries[0]
        XCTAssertTrue(sourceEdited.sourceTranscriptText == "Ёжик 🦔 Pichi и Pichi." && sourceEdited.rawText == sourceOriginal.rawText,
            "Source edits repair all repeated terms and preserve exact immutable ASR bytes")
        XCTAssertTrue(sourceEdited.processedText.contains("Pichi") && sourceEdited.originalProcessedText == sourceOriginal.processedText,
            "Explicit source corrections override divergent AI output and preserve its original bytes")
        XCTAssertTrue(self.store.search(query: "Pichi").map(\.id) == [sourceOriginal.id] && sourceEdited.searchRecord.text.contains("Pichi"))
        XCTAssertTrue(!self.store.applyWordCorrection(entryID: sourceOriginal.id, expectedText: sourceOriginal.rawText,
            range: sourceRange, replacement: "Stale", profile: self.profile, isOriginal: true))
        self.store.attachAudio(self.laterAudio, to: sourceOriginal.id)
        await self.store.finishPendingWrites()
        let sourceReloaded = try await self.reload()
        XCTAssertTrue(sourceReloaded == self.store.entries && sourceReloaded[0].correctedRawText == sourceEdited.correctedRawText,
            "Corrected source survives audio attachment and SQLite reload")
        let sourceBackup = try JSONDecoder().decode([TranscriptionHistoryEntry].self, from: JSONEncoder().encode(self.store.makeBackupPayload()))
        XCTAssertTrue(sourceBackup == self.store.entries)
        let identical = TranscriptionHistoryEntry(rawText: "Приложение PGI.", processedText: "Приложение PGI.",
            appName: "Synthetic", windowTitle: "Synthetic", wasAIProcessed: false)
        self.store.restore(from: [identical])
        XCTAssertTrue(self.store.applyWordCorrection(entryID: identical.id, expectedText: identical.rawText,
            range: (identical.rawText as NSString).range(of: "PGI"), replacement: "Pichi AI", profile: self.profile, isOriginal: true))
        XCTAssertTrue(self.store.entries[0].sourceTranscriptText == "Приложение Pichi AI." &&
            self.store.entries[0].clipboardText == "Приложение Pichi AI." && self.store.entries[0].rawText == identical.rawText &&
            self.store.entries[0].originalProcessedText == identical.processedText,
            "Identical source/final text shares the exact user correction while preserving both model outputs")
    }

    func testCorrectedSourceReachesTheFormattedText() {
        let correctionCases: [(String, String, String, String)] = [
            ("Итак, проверим Peachi AI, Newo и Asprity.", "Итак, проверим Pichi AI, Newo и Asprity.", "Итак, проверим Peach I, Newa и aspirity.", "Итак, проверим Pichi AI, Newa и aspirity."),
            ("Проверь Peachi AI, потом Asprity и Arcody.", "Проверь Pichi AI, потом Aspirity и Aircody.", "Проверь Peach I,\nпотом aspirity и Arcodi!", "Проверь Pichi AI,\nпотом Aspirity и Aircody!"),
            ("Сначала Pech AI, потом Pech AI.", "Сначала Pech AI, потом Pichi AI.", "Сначала Peach I,\nпотом Peach I.", "Сначала Peach I,\nпотом Pichi AI."),
            ("Тут Pech.", "Тут Pichi AI.", "Тут Peach!", "Тут Pichi AI!"),
            ("Тут старый термин.", "Тут термин.", "Тут старый, термин!", "Тут термин!"),
            ("Hello world", "Hello friend", "Hello,\nworld!", "Hello,\nfriend!"),
            ("Ёжик 🦔 Pech AI.", "Ёжик 🦔 Pichi AI.", "Ёжик 🦔 Peach I!", "Ёжик 🦔 Pichi AI!"),
            ("Тут модель.", "Тут Pichi AI модель.", "Тут модель!", "Тут Pichi AI модель!"),
            ("тут Pech.", "тут Pichi.", "Тут Pichi!", "Тут Pichi!"),
            ("Слово.", "Термин.", "", "Термин."),
        ]
        for (raw, corrected, formatted, expected) in correctionCases {
            let result = SourceTranscriptCorrection.apply(original: raw, corrected: corrected, to: formatted)
            XCTAssertTrue(result == expected, "Source correction must reach the selected final span: \(result)")
            XCTAssertTrue(SourceTranscriptCorrection.apply(original: raw, corrected: corrected, to: result) == result,
                "Repeated reconciliation cannot duplicate an inserted compound")
        }
        let repeatedSource = "Проверь Alfa AI, или, например, Beta Voice, или другое, например, Game и Testo."
        let repeatedCorrected = "Проверь Alpha AI, или, например, Beta Voice, или другое, например, Gamma и Test."
        let repeatedFormatted = "Проверь Alf I, например, Beta Voice, или другое, например, Gama и testo."
        let settled = SourceTranscriptCorrection.apply(original: repeatedSource, corrected: repeatedCorrected, to: repeatedFormatted)
        XCTAssertTrue(settled.contains("Alpha AI") && settled.contains("Gamma") && settled.contains("Test"))
        XCTAssertTrue(SourceTranscriptCorrection.apply(original: repeatedSource, corrected: repeatedCorrected, to: settled) == settled,
            "Repeated context and punctuation must settle before a correction is persisted")
        let reverted = TranscriptionHistoryEntry(rawText: "Тут Pech AI.", processedText: "Тут Pichi AI!",
            appName: "Synthetic", windowTitle: "Synthetic", wasAIProcessed: true,
            originalProcessedText: "Тут Peach I!", correctedRawText: "Тут Pichi AI.").replacingSourceText("Тут Pech AI.")
        XCTAssertTrue(reverted.processedText == "Тут Pech AI!", "Reverting a source correction also changes its final occurrence")
        let large = String(repeating: "one two ", count: 3000)
        XCTAssertTrue(SourceTranscriptCorrection.apply(original: large, corrected: large + "Pichi AI", to: "AI rewrite") == large + "Pichi AI",
            "Oversized alignment falls back to authoritative corrected source within a bounded token budget")
    }

    func testOldMismatchedEntriesAreReconciledOnce() async throws {
        let legacyCorrected = TranscriptionHistoryEntry(rawText: "Тут Peachi AI.", processedText: "Тут Peach I!",
            appName: "Synthetic", windowTitle: "Synthetic", wasAIProcessed: true, audio: self.audio,
            correctedRawText: "Тут Pichi AI.")
        let legacyURL = self.root.appendingPathComponent("source-reconciliation.sqlite3")
        let legacyWriter = self.databases.makeWriter(defaults: self.defaults, url: legacyURL)
        let legacyStore = self.databases.makeStore(writer: legacyWriter)
        try await legacyStore.waitUntilLoaded()
        legacyStore.restore(from: [legacyCorrected])
        await legacyStore.finishPendingWrites()
        XCTAssertTrue(legacyStore.entries[0].processedText == "Тут Pichi AI!")
        // Seed a genuinely old, mismatched row directly through the legacy writer.
        legacyWriter.write(upserts: [legacyCorrected], deletes: [], replacing: true) { _ in }
        let migrationWriteError = await legacyWriter.drain()
        XCTAssertTrue(migrationWriteError == nil)
        let repairedStore = self.databases.makeStore(writer: legacyWriter)
        try await repairedStore.waitUntilLoaded()
        await repairedStore.finishPendingWrites()
        let repaired = repairedStore.entries[0]
        XCTAssertTrue(repaired.processedText == "Тут Pichi AI!" && repaired.rawText == legacyCorrected.rawText &&
            repaired.audio == legacyCorrected.audio && repaired.originalProcessedText == legacyCorrected.processedText &&
            repaired.searchRevision != nil, "Existing manual source edits reconcile on load without changing provenance")
        let stableStore = self.databases.makeStore(writer: legacyWriter)
        try await stableStore.waitUntilLoaded()
        XCTAssertTrue(stableStore.entries[0] == repaired, "Reopening an already-repaired entry is a no-op")
    }

    func testConfirmedFragmentsFollowTheirWords() async throws {
        let groupedOriginal = TranscriptionHistoryEntry(rawText: "Ёжик 🦔 Pichi AI и Term.", processedText: "Ёжик 🦔 Peach I, и Term!",
            appName: "Synthetic", windowTitle: "Synthetic", wasAIProcessed: true, audio: self.audio)
        self.store.restore(from: [groupedOriginal])
        let compoundRange = (groupedOriginal.rawText as NSString).range(of: "Pichi AI")
        XCTAssertTrue(self.store.applyWordCorrection(entryID: groupedOriginal.id, expectedText: groupedOriginal.rawText,
            range: compoundRange, replacement: "Pichi AI", profile: self.profile, isOriginal: true),
            "Saving an unchanged multiword selection confirms one persistent fragment")
        let grouped = self.store.entries[0]
        XCTAssertTrue(grouped.sourceFragments.count == 1 && grouped.sourceFragments[0].range == compoundRange &&
            grouped.sourceFragments[0].text == "Pichi AI" && grouped.processedText == "Ёжик 🦔 Pichi AI, и Term!",
            "The grouped range includes its space and overrides a divergent formatted compound")
        XCTAssertTrue(!self.store.applyWordCorrection(entryID: grouped.id, expectedText: grouped.sourceTranscriptText,
            range: compoundRange, replacement: "Pichi AI", profile: self.profile, isOriginal: true), "Repeated grouping is a no-op")
        let prefixRange = (grouped.sourceTranscriptText as NSString).range(of: "Ёжик")
        XCTAssertTrue(self.store.applyWordCorrection(entryID: grouped.id, expectedText: grouped.sourceTranscriptText,
            range: prefixRange, replacement: "Большой Ёжик", profile: self.profile, isOriginal: true))
        let shifted = self.store.entries[0]
        XCTAssertTrue(shifted.sourceFragments.first { $0.text == "Pichi AI" }?.range == (shifted.sourceTranscriptText as NSString).range(of: "Pichi AI"),
            "Editing before a group shifts its UTF16 range across a Unicode prefix")
        let component = (shifted.sourceTranscriptText as NSString).range(of: "AI")
        XCTAssertTrue(self.store.applyWordCorrection(entryID: grouped.id, expectedText: shifted.sourceTranscriptText,
            range: component, replacement: "Enablement", profile: self.profile, isOriginal: true))
        let changedGroup = self.store.entries[0]
        XCTAssertTrue(changedGroup.sourceFragments.contains { $0.text == "Pichi Enablement" && $0.isValid(in: changedGroup.sourceTranscriptText) },
            "Editing a component keeps the full group together")
        self.store.attachAudio(self.laterAudio, to: grouped.id)
        await self.store.finishPendingWrites()
        let groupReload = try await self.reload()
        XCTAssertTrue(groupReload == self.store.entries && groupReload[0].sourceFragments == changedGroup.sourceFragments,
            "Grouped terms survive audio attachment and persistence")
        let groupBackup = try JSONDecoder().decode([TranscriptionHistoryEntry].self, from: JSONEncoder().encode(self.store.makeBackupPayload()))
        XCTAssertTrue(groupBackup == self.store.entries)
        let entireGroup = (self.store.entries[0].sourceTranscriptText as NSString).range(of: "Pichi Enablement")
        XCTAssertTrue(self.store.applyWordCorrection(entryID: grouped.id, expectedText: self.store.entries[0].sourceTranscriptText,
            range: entireGroup, replacement: "", profile: self.profile, isOriginal: true))
        XCTAssertTrue(!self.store.entries[0].sourceFragments.contains { $0.text.contains("Pichi") }, "Deleting a group removes its metadata")
        let invalidGroup = TranscriptionHistoryEntry.SourceFragment(location: 0, length: 5, text: "wrong")
        let sanitized = TranscriptionHistoryEntry(rawText: "hello", processedText: "hello", appName: "Synthetic", windowTitle: "Synthetic",
            wasAIProcessed: false, sourceFragments: [invalidGroup])
        XCTAssertTrue(sanitized.sourceFragments.isEmpty, "A stale fragment cannot highlight unrelated text")
        let compoundSource = "Open Pech AI now and Pech later."
        let compound = TranscriptionHistoryEntry(rawText: compoundSource, processedText: compoundSource,
            appName: "Synthetic", windowTitle: "Synthetic", wasAIProcessed: false, audio: self.audio)
        self.store.restore(from: [compound])
        let compoundSelection = (compoundSource as NSString).range(of: "Pech AI")
        XCTAssertTrue(self.store.applyWordCorrection(entryID: compound.id, expectedText: compoundSource,
            range: (compoundSource as NSString).range(of: "Pech"), replacement: "Pichi", profile: self.profile,
            isOriginal: true, confirmationRange: compoundSelection))
        let expanded = self.store.entries[0]
        let expandedFragment = expanded.sourceFragments.first { $0.text == "Pichi AI" }!
        XCTAssertTrue(expanded.sourceTranscriptText == "Open Pichi AI now and Pichi later." &&
            expanded.originalSourceRange(for: expandedFragment.range) == compoundSelection,
            "A known compound keeps its unchanged component and original audio span while the edited word propagates")
    }

    func testReturnOnOneSavedWordReplaysOnlyThatFragmentAfterReload() async throws {
        let text = "Orbidesk and Orbidesk"
        let entry = TranscriptionHistoryEntry(rawText: text, processedText: text, appName: "Synthetic", windowTitle: "", wasAIProcessed: false, audio: self.audio)
        self.store.restore(from: [entry])
        let original = (text as NSString).range(of: "Orbidesk", options: .backwards)
        XCTAssertTrue(self.store.applyWordCorrection(entryID: entry.id, expectedText: text, range: original, replacement: "Orbit", profile: self.profile, isOriginal: true))
        await self.store.finishPendingWrites()
        let reloaded = try await self.reload()
        let saved = try XCTUnwrap(reloaded.first)
        let view = HistoryTextComparisonView(entry: saved, copy: { _ in true }, historyStore: self.store)
        let selected = (saved.sourceTranscriptText as NSString).range(of: "Orbit", options: .backwards)
        let edit = try XCTUnwrap(DictionaryInlineTextEdit(sourceText: saved.sourceTranscriptText, range: selected))
        XCTAssertNil(DictionaryInlineCorrection.explicitCandidate(for: edit, replacement: edit.heardText))
        var indices: [Int] = []
        view.confirmSavedFragment(edit) { indices.append($0) }
        XCTAssertEqual(indices, [1])
        let index = try XCTUnwrap(indices.first)
        XCTAssertEqual(saved.sourceFragments[index].originalRange, original)
        XCTAssertEqual(self.store.entries, reloaded)
        let untouched = try XCTUnwrap(DictionaryInlineTextEdit(sourceText: saved.sourceTranscriptText,
            range: (saved.sourceTranscriptText as NSString).range(of: "and")))
        view.confirmSavedFragment(untouched) { _ in XCTFail("An unchanged ordinary word has no saved correction") }
        XCTAssertTrue(self.store.applyWordCorrection(entryID: entry.id, expectedText: saved.sourceTranscriptText, range: selected, replacement: "Orbit Desk", profile: self.profile, isOriginal: true))
        view.confirmSavedFragment(edit) { _ in XCTFail("A superseded word cannot authorize audio") }
    }

    func testRepeatedTermsKeepTheirApprovalAndAudioPlace() async throws {
        let repeated = TranscriptionHistoryEntry(rawText: "Ёжик 🦔 Pech и Pech, ещё Term. Pechwork PECH.",
            processedText: "Ёжик 🦔 Pech и Pech, ещё Term. Pechwork PECH.",
            appName: "Synthetic", windowTitle: "Synthetic", wasAIProcessed: false, audio: self.audio)
        self.store.restore(from: [repeated])
        let selected = (repeated.rawText as NSString).range(of: "Pech", options: .backwards,
            range: NSRange(location: 0, length: (repeated.rawText as NSString).range(of: ",").location))
        XCTAssertTrue(self.store.applyWordCorrection(entryID: repeated.id, expectedText: repeated.rawText,
            range: selected, replacement: "Pichi AI", profile: self.profile, isOriginal: true))
        let repeatEdited = self.store.entries[0]
        XCTAssertTrue(repeatEdited.sourceTranscriptText == "Ёжик 🦔 Pichi AI и Pichi AI, ещё Term. Pechwork PECH.",
            "Exact repeated phrases propagate without changing substrings or other capitalization")
        XCTAssertTrue(repeatEdited.processedText == repeatEdited.sourceTranscriptText && repeatEdited.rawText == repeated.rawText &&
            repeatEdited.audio == self.audio && repeatEdited.sourceFragments.count == 2)
        let selectedFragment = repeatEdited.sourceFragments[1]
        let approval = selectedFragment.correctionID!
        XCTAssertTrue(selectedFragment.originalRange == selected && repeatEdited.originalSourceRange(for: selectedFragment.range) == selected,
            "The selected repeated term retains its exact immutable ASR occurrence")
        let prefix = (repeatEdited.sourceTranscriptText as NSString).range(of: "Ёжик")
        XCTAssertTrue(self.store.applyWordCorrection(entryID: repeated.id, expectedText: repeatEdited.sourceTranscriptText,
            range: prefix, replacement: "Большой Ёжик", profile: self.profile, isOriginal: true))
        let prefixEdited = self.store.entries[0]
        let retained = prefixEdited.sourceFragments.first { $0.correctionID == approval }!
        XCTAssertTrue(retained.location > selectedFragment.location && retained.text == "Pichi AI" &&
            prefixEdited.originalSourceRange(for: retained.range) == selected,
            "A later unrelated correction shifts but does not revoke a queued pronunciation approval")
        let nextRange = (prefixEdited.sourceTranscriptText as NSString).range(of: "Term")
        XCTAssertTrue(prefixEdited.originalSourceRange(for: nextRange) == (repeated.rawText as NSString).range(of: "Term"),
            "Later corrections align against immutable raw text despite earlier length changes")
        XCTAssertTrue(self.store.applyWordCorrection(entryID: repeated.id, expectedText: prefixEdited.sourceTranscriptText,
            range: nextRange, replacement: "Термин", profile: self.profile, isOriginal: true))
        let sequential = self.store.entries[0]
        XCTAssertTrue(sequential.sourceFragments.contains { $0.correctionID == approval }, "A second distinct correction preserves the first approval")
        await self.store.finishPendingWrites()
        let sequentialReload = try await self.reload()
        XCTAssertTrue(sequentialReload == self.store.entries && sequentialReload[0].sourceFragments.contains { $0.correctionID == approval },
            "Approval identity and original occurrence survive persistence")
        let overwritten = sequential.sourceFragments.first { $0.correctionID == approval }!
        XCTAssertTrue(self.store.applyWordCorrection(entryID: repeated.id, expectedText: sequential.sourceTranscriptText,
            range: overwritten.range, replacement: "Other", profile: self.profile, isOriginal: true))
        XCTAssertTrue(!self.store.entries[0].sourceFragments.contains { $0.correctionID == approval },
            "Overwriting a confirmed target revokes its queued evidence instead of approving unrelated text")
        let legacyFragment = try JSONDecoder().decode(TranscriptionHistoryEntry.SourceFragment.self,
            from: Data(#"{"location":0,"length":5,"text":"hello"}"#.utf8))
        XCTAssertTrue(legacyFragment.correctionID == nil && legacyFragment.originalRange == nil && legacyFragment.isValid(in: "hello"),
            "Legacy grouped fragments decode without new provenance fields")
    }
}
