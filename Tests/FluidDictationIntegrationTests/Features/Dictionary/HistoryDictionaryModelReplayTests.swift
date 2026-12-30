@testable import FluidVoice_Debug
import Foundation
import XCTest

#if DEBUG
@MainActor
final class HistoryDictionaryModelReplayTests: XCTestCase {
    private typealias Receipt = DictionaryAudioLearningService.SavedCorrection
    private let entry = SettingsStore.CustomDictionaryEntry(triggers: ["synthetik"], replacement: "Synthetic")
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var fileURL: URL { self.directory.appendingPathComponent("profiles.json") }
    private let recording = UUID()
    private let request = UUID()
    private var warmed: [String] = []
    private var store: PronunciationDictionaryStore!
    private var settings: SettingsStore!
    private var worker: DictionaryAudioLearningService!
    private var extract: @MainActor (DictionaryLearningAudioEvidence) async throws -> PronunciationEnrollmentCapture = {
        .init(values: [1, 0], sourceFrameCount: 4, modelKey: $0.modelKey)
    }

    override func setUp() async throws {
        try await super.setUp()
        let guest = try PichiMeetingGuestProfile()
        let defaults = try XCTUnwrap(CorrectionMemoryDefaults(suiteName: nil))
        let settings = SettingsStore(defaults: defaults, initializeDesktop: false)
        settings.customDictionaryEntries = [self.entry]
        self.settings = settings
        self.store = PronunciationDictionaryStore(fileURL: self.fileURL)
        self.worker = DictionaryAudioLearningService(
            store: self.store,
            settings: settings,
            textRejections: DictionaryTextRejectionStore(defaults: defaults),
            prepareSavedPronunciations: { [weak self] key in self?.warmed.append(key) },
            extract: { [weak self] evidence in
                guard let self else { throw CancellationError() }
                return try await self.extract(evidence)
            },
            canProcess: { true },
            canProcessHistory: { true }
        )
        addTeardownBlock { @MainActor [self] in
            await self.worker.prepareForPrivateProfileTransition()
            guest.restore()
            if FileManager.default.fileExists(atPath: directory.path) { try FileManager.default.removeItem(at: directory) }
        }
    }

    private func evidence(_ key: String, recordingID: UUID? = nil, spelling: String = "synthetik") -> DictionaryLearningAudioEvidence {
        .init(
            recordingID: recordingID ?? self.recording,
            modelKey: key,
            observedText: spelling,
            sourceWordRange: 0..<1,
            sourceSampleRange: 0..<3,
            focalSampleRange: 1..<3,
            samples: [0, 0.25, -0.25]
        )
    }

    private func save(_ key: String, history: Bool = true, publishing: DictionaryAudioLearningService.TargetPublication = .unchanged,
                      entry: SettingsStore.CustomDictionaryEntry? = nil, request: UUID? = nil, recordingID: UUID? = nil) async throws -> Receipt? {
        let completed = expectation(description: "History approval resolved")
        let evidence = self.evidence(key, recordingID: recordingID)
        var receipt: Receipt?
        let accepted = self.worker.enqueue(
            entry: entry ?? self.entry,
            evidenceID: request ?? self.request,
            explicitHistory: history,
            isValid: { true },
            publishTarget: { publishing },
            didPersist: { receipt = $0; completed.fulfill() },
            didFail: { completed.fulfill() },
            prepare: { evidence }
        )
        XCTAssertTrue(accepted)
        await fulfillment(of: [completed], timeout: 3)
        return receipt
    }

    func testLearningKeepsBothRecordingsWhenTheNextCorrectionAddsAVariant() async throws {
        try await self.queueTwoCorrections(undoFirst: false)
    }

    func testUndoOfOlderSpellingKeepsTheNewerRecording() async throws {
        try await self.queueTwoCorrections(undoFirst: true)
    }

    func testManualEditsStillRetirePendingEvidence() {
        var expanded = self.entry
        expanded.triggers.append("second")
        let eligible = DictionaryAudioLearningService.entryStillEligible
        XCTAssertTrue(eligible(self.entry, [expanded], false))
        XCTAssertFalse(eligible(expanded, [self.entry], false))
        XCTAssertFalse(eligible(self.entry, [expanded, self.entry], false))
        XCTAssertFalse(eligible(self.entry, [], false))
        expanded.caseSensitive.toggle()
        XCTAssertFalse(eligible(self.entry, [expanded], false))
        expanded.caseSensitive.toggle()
        expanded.replacement = "Another"
        XCTAssertFalse(eligible(self.entry, [expanded], false))
    }

    private func queueTwoCorrections(undoFirst: Bool) async throws {
        let previous = SettingsStore.shared.automaticDictionaryLearningEnabled
        SettingsStore.shared.automaticDictionaryLearningEnabled = true
        defer { SettingsStore.shared.automaticDictionaryLearningEnabled = previous }
        await self.worker.pauseForForegroundAdmission()
        let completed = expectation(description: "Second correction finished")
        let first = UUID(), second = UUID()
        var firstReceipt: Receipt?
        for (id, spelling) in [(first, "пиччи"), (second, "пи чи")] {
            let candidate = AutomaticDictionaryCorrectionCandidate(heardText: spelling, correctedText: "Pichi")
            let saved = try XCTUnwrap(self.worker.saveCorrectionWithoutAudio(
                candidate: candidate, evidenceID: id, learnSpelling: true, isValid: { true }
            ))
            XCTAssertEqual(saved.addedTrigger, spelling)
            if id == first { firstReceipt = saved }
            let evidence = self.evidence("test-model", recordingID: id, spelling: spelling)
            XCTAssertTrue(self.worker.enqueue(entry: saved.entry, evidenceID: id, explicitHistory: false,
                isValid: { true }, didPersist: { _ in if id == second { completed.fulfill() } },
                prepare: { evidence }))
        }
        XCTAssertEqual(self.settings.customDictionaryEntries.last?.triggers, ["пиччи", "пи чи"])
        if undoFirst {
            let undone = try await self.worker.undoSavedCorrection(XCTUnwrap(firstReceipt))
            XCTAssertTrue(undone)
            XCTAssertEqual(self.settings.customDictionaryEntries.last?.triggers, ["пи чи"])
        }
        self.worker.resumeAfterForegroundAdmission()
        await fulfillment(of: [completed], timeout: 3)
        let profiles = await self.store.allProfiles()
        XCTAssertEqual(profiles.count, 1)
        XCTAssertEqual(Set(profiles.flatMap(\.enrollments).compactMap(\.sourceRecordingID)), undoFirst ? [second] : [first, second])
    }

    func testOneHistoryApprovalCanTrainTwoModelsWithoutTransferringUndo() async throws {
        let firstResult = try await self.save("synthetic-gigaam")
        let first = try XCTUnwrap(firstResult)
        let secondResult = try await self.save("parakeet-v3")
        let second = try XCTUnwrap(secondResult)
        XCTAssertNotEqual(first.id, second.id)
        XCTAssertEqual(first.historyRequestID, self.request)
        XCTAssertEqual(second.historyRequestID, self.request)
        let duplicateResult = try await self.save("parakeet-v3")
        let duplicate = try XCTUnwrap(duplicateResult)
        XCTAssertTrue(duplicate.wasAlreadyPresent)
        XCTAssertEqual(duplicate.id, second.id)
        XCTAssertEqual(self.warmed, ["synthetic-gigaam", "parakeet-v3"])
        let didUndoDuplicate = try await self.worker.undoSavedCorrection(duplicate)
        XCTAssertFalse(didUndoDuplicate)
        let before = await self.store.allProfiles()
        XCTAssertEqual(Set(before.flatMap(\.enrollments).compactMap(\.originalAudioID)), [first.id, second.id])
        let didUndo = try await self.worker.undoSavedCorrection(second)
        XCTAssertTrue(didUndo)
        let after = await self.store.allProfiles()
        XCTAssertEqual(after.map(\.modelKey), ["synthetic-gigaam"])
        let remaining = try XCTUnwrap(after.first?.enrollments.first)
        let audio = try await self.store.originalAudioSamples(for: remaining, entryID: self.entry.id)
        XCTAssertEqual(audio, [0.25, -0.25])
        XCTAssertEqual(self.worker.dictionaryEntries, [self.entry])
    }

    private func savedSample(_ key: String, entry: SettingsStore.CustomDictionaryEntry? = nil) async throws
        -> (receipt: Receipt, capture: PronunciationEnrollmentCapture) {
        let result = try await self.save(key, entry: entry)
        let receipt = try XCTUnwrap(result)
        XCTAssertFalse(receipt.wasAlreadyPresent)
        let profiles = await self.store.allProfiles()
        let capture = try XCTUnwrap(profiles.flatMap(\.enrollments).first { $0.originalAudioID == receipt.id })
        return (receipt, capture)
    }

    private func evict(_ sample: Receipt, modelKey: String) async throws -> [PronunciationEnrollmentCapture] {
        var newer: [UUID] = []
        for _ in 0..<10 {
            let result = try await self.save(modelKey, entry: sample.entry, request: UUID(), recordingID: UUID())
            let saved = try XCTUnwrap(result)
            XCTAssertFalse(saved.wasAlreadyPresent)
            newer.append(saved.id)
        }
        let profiles = await self.store.allProfiles()
        let kept = try XCTUnwrap(profiles.first { $0.dictionaryEntryID == sample.entry.id && $0.modelKey == modelKey })
        XCTAssertEqual(kept.enrollments.compactMap(\.originalAudioID), newer)
        XCTAssertFalse(kept.enrollments.contains { $0.originalAudioID == sample.id })
        return kept.enrollments
    }

    func testUndoAfterEvictionCannotDeleteTheRelearnedSampleOrAnotherModel() async throws {
        let key = "parakeet-v3"
        let first = try await self.savedSample(key)
        let other = try await self.savedSample("synthetic-gigaam")
        let kept = try await self.evict(first.receipt, modelKey: key)
        let fresh = try await self.savedSample(key)
        XCTAssertEqual(fresh.receipt.id, first.receipt.id)
        XCTAssertNotEqual(fresh.capture, first.capture)
        let repeated = try await self.save(key)
        let duplicate = try XCTUnwrap(repeated)
        XCTAssertTrue(duplicate.wasAlreadyPresent)
        for stale in [first.receipt, duplicate] {
            let undone = try await self.worker.undoSavedCorrection(stale)
            XCTAssertFalse(undone)
        }
        let profiles = await self.store.allProfiles()
        let retained = Array(kept.dropFirst())
        XCTAssertEqual(profiles.first { $0.modelKey == key }?.enrollments, retained + [fresh.capture])
        XCTAssertEqual(profiles.first { $0.modelKey == other.capture.modelKey }?.enrollments, [other.capture])
        let clip = try await self.store.originalAudioSamples(for: fresh.capture, entryID: self.entry.id)
        XCTAssertEqual(clip, [0.25, -0.25])
        for current in [fresh.receipt, other.receipt] {
            let undone = try await self.worker.undoSavedCorrection(current)
            XCTAssertTrue(undone)
        }
        let remaining = await self.store.allProfiles()
        XCTAssertEqual(remaining.flatMap(\.enrollments), retained)
        XCTAssertEqual(self.worker.dictionaryEntries, [self.entry])
    }

    func testManualRemovalEndsOnlyTheDeletedSamplesUndoAfterRelearningTheSameID() async throws {
        let key = "parakeet-v3"
        let first = try await self.savedSample(key)
        let other = try await self.savedSample("synthetic-gigaam")
        try await self.worker.removeSavedSample(first.capture, dictionaryEntryID: self.entry.id, expectedProfileLabel: self.entry.replacement)
        let fresh = try await self.savedSample(key)
        XCTAssertEqual(first.receipt.id, fresh.receipt.id)
        XCTAssertNotEqual(first.capture, fresh.capture)
        do {
            try await self.worker.removeSavedSample(first.capture, dictionaryEntryID: self.entry.id, expectedProfileLabel: self.entry.replacement)
            XCTFail("Repeating the original deletion must not retire the new sample")
        } catch PronunciationDictionaryStoreError.staleEvidence {}

        let stale = try await self.worker.undoSavedCorrection(first.receipt)
        XCTAssertFalse(stale)
        let profiles = await self.store.allProfiles()
        XCTAssertEqual(profiles.first { $0.modelKey == key }?.enrollments, [fresh.capture])
        XCTAssertEqual(profiles.first { $0.modelKey == other.capture.modelKey }?.enrollments, [other.capture])
        let undone = try await self.worker.undoSavedCorrection(fresh.receipt)
        XCTAssertTrue(undone)
        let remaining = await self.store.allProfiles()
        XCTAssertEqual(remaining.flatMap(\.enrollments), [other.capture])
        let otherUndone = try await self.worker.undoSavedCorrection(other.receipt)
        XCTAssertTrue(otherUndone)
        XCTAssertEqual(self.worker.dictionaryEntries, [self.entry])
    }

    func testManualRemovalFindsAnOlderReceiptWhenTheSameWordHasAnotherAudioRange() async throws {
        let key = "parakeet-v3"
        let first = try await self.savedSample(key)
        // These clips share the recording and word range but are separate store enrollments.
        let shifted = DictionaryLearningAudioEvidence(recordingID: self.recording,
            modelKey: key,
            observedText: "synthetik",
            sourceWordRange: 0..<1,
            sourceSampleRange: 0..<3,
            focalSampleRange: 0..<2,
            samples: [0, 0.25, -0.25])
        let saved = expectation(description: "Second audio range saved")
        var second: Receipt?
        XCTAssertTrue(self.worker.enqueue(entry: self.entry,
            evidenceID: UUID(),
            isValid: { true },
            didPersist: { second = $0; saved.fulfill() },
            prepare: { shifted }))
        await fulfillment(of: [saved], timeout: 3)
        let other = try XCTUnwrap(second)
        XCTAssertFalse(other.wasAlreadyPresent)
        try await self.worker.removeSavedSample(first.capture, dictionaryEntryID: self.entry.id, expectedProfileLabel: self.entry.replacement)
        let fresh = try await self.savedSample(key)
        XCTAssertEqual(first.receipt.id, fresh.receipt.id)
        let stale = try await self.worker.undoSavedCorrection(first.receipt)
        XCTAssertFalse(stale)
        let otherUndone = try await self.worker.undoSavedCorrection(other)
        XCTAssertTrue(otherUndone)
        let remaining = await self.store.allProfiles()
        XCTAssertEqual(remaining.flatMap(\.enrollments), [fresh.capture])
    }

    func testUndoAfterManualRemovalCannotDiscardALaterPendingReplay() async throws {
        let first = try await self.savedSample("parakeet-v3")
        try await self.worker.removeSavedSample(first.capture, dictionaryEntryID: self.entry.id, expectedProfileLabel: self.entry.replacement)
        await self.worker.pauseForForegroundAdmission()
        defer { self.worker.resumeAfterForegroundAdmission() }
        let evidence = self.evidence(first.capture.modelKey)
        XCTAssertTrue(self.worker.enqueue(entry: self.entry, evidenceID: self.request, isValid: { true }, prepare: { evidence }))
        let stale = try await self.worker.undoSavedCorrection(first.receipt)
        XCTAssertFalse(stale)
        XCTAssertEqual(self.worker.pendingCount, 1)
        self.worker.discardPendingEvidence(self.request)
    }

    private func saveSpelling(for key: String) throws -> Receipt {
        self.settings.automaticDictionaryLearningEnabled = true
        let id = HistoryDictionaryAudioLearningService.sampleID(for: self.request, modelKey: key)
        let edit = DictionaryAudioLearningService.HistoryEdit(entryID: self.recording,
            original: NSRange(location: 0, length: 5),
            approvalID: UUID(),
            requestID: self.request)
        let word = try XCTUnwrap(self.worker.saveCorrectionWithoutAudio(
            candidate: .init(heardText: "пиччи", correctedText: "Pichi"),
            evidenceID: id,
            learnSpelling: true,
            history: edit,
            isValid: { true }))
        XCTAssertEqual(word.addedTrigger, "пиччи")
        return word
    }

    func testRelearningAnEvictedCombinedSaveCannotReuseEitherOldReceipt() async throws {
        let key = "synthetic-gigaam"
        let word = try self.saveSpelling(for: key)
        let combined = try await self.savedSample(key, entry: word.entry)
        XCTAssertEqual(combined.receipt.addedTrigger, word.addedTrigger)
        let kept = try await self.evict(combined.receipt, modelKey: key)
        let replay = try await self.savedSample(key, entry: word.entry)
        XCTAssertEqual(replay.receipt.id, word.id)
        XCTAssertNil(replay.receipt.addedTrigger)
        for previous in [word, combined.receipt] {
            let stale = try await self.worker.undoSavedCorrection(previous)
            XCTAssertFalse(stale)
        }
        let before = await self.store.allProfiles()
        XCTAssertEqual(before.flatMap(\.enrollments), Array(kept.dropFirst()) + [replay.capture])
        let undone = try await self.worker.undoSavedCorrection(replay.receipt)
        XCTAssertTrue(undone)
        let after = await self.store.allProfiles()
        XCTAssertEqual(after.flatMap(\.enrollments), Array(kept.dropFirst()))
        XCTAssertEqual(self.worker.dictionaryEntries, [self.entry, word.entry])
    }

    func testUnchangedAudioAndALaterSpellingWithTheSameIDKeepSeparateUndoRights() async throws {
        let key = "synthetic-gigaam"
        let existing = SettingsStore.CustomDictionaryEntry(triggers: ["manual"], replacement: "Pichi")
        self.settings.customDictionaryEntries = [existing]
        for audioFirst in [false, true] {
            let audio = try await self.savedSample(key, entry: existing)
            let spelling = try self.saveSpelling(for: key)
            XCTAssertEqual(spelling.id, audio.receipt.id)
            let repeated = try await self.save(key, entry: spelling.entry)
            XCTAssertTrue(try XCTUnwrap(repeated).wasAlreadyPresent)
            let first = try await self.worker.undoSavedCorrection(audioFirst ? audio.receipt : spelling)
            XCTAssertTrue(first)
            let remaining = await self.store.allProfiles()
            XCTAssertEqual(remaining.flatMap(\.enrollments), audioFirst ? [] : [audio.capture])
            XCTAssertEqual(self.worker.dictionaryEntries, [audioFirst ? spelling.entry : existing])
            let second = try await self.worker.undoSavedCorrection(audioFirst ? spelling : audio.receipt)
            XCTAssertTrue(second)
            let empty = await self.store.allProfiles()
            XCTAssertTrue(empty.isEmpty)
            XCTAssertEqual(self.worker.dictionaryEntries, [existing])
        }
    }

    func testManualRemovalEndsBothCopiesOfACombinedSaveWithoutGivingItsSpellingToTheReplay() async throws {
        let key = "synthetic-gigaam"
        let word = try self.saveSpelling(for: key)
        let combined = try await self.savedSample(key, entry: word.entry)
        XCTAssertEqual(combined.receipt.addedTrigger, word.addedTrigger)
        try await self.worker.removeSavedSample(combined.capture, dictionaryEntryID: word.entry.id, expectedProfileLabel: word.entry.replacement)
        let replay = try await self.savedSample(key, entry: word.entry)
        XCTAssertEqual(replay.receipt.id, word.id)
        for previous in [word, combined.receipt] {
            let stale = try await self.worker.undoSavedCorrection(previous)
            XCTAssertFalse(stale)
        }
        let undone = try await self.worker.undoSavedCorrection(replay.receipt)
        XCTAssertTrue(undone)
        let remaining = await self.store.allProfiles()
        XCTAssertTrue(remaining.isEmpty)
        XCTAssertEqual(self.worker.dictionaryEntries, [self.entry, word.entry])
    }

    func testCancelledStaleProfileAndFailedManualRemovalKeepTheOriginalUndo() async throws {
        let first = try await self.savedSample("parakeet-v3")
        let cancelled = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            try await self.worker.removeSavedSample(first.capture, dictionaryEntryID: self.entry.id, expectedProfileLabel: self.entry.replacement)
        }
        do {
            try await cancelled.value
            XCTFail("Cancelled removal succeeded")
        } catch is CancellationError {}
        do {
            let guest = try PichiMeetingGuestProfile()
            defer { guest.restore() }
            try await self.worker.removeSavedSample(first.capture, dictionaryEntryID: self.entry.id, expectedProfileLabel: self.entry.replacement)
            XCTFail("Removal crossed a profile change")
        } catch PronunciationDictionaryStoreError.staleEvidence {}
        let backup = self.directory.appendingPathComponent("saved.json")
        try FileManager.default.moveItem(at: self.fileURL, to: backup)
        try FileManager.default.createDirectory(at: self.fileURL, withIntermediateDirectories: false)
        do {
            try await self.worker.removeSavedSample(first.capture, dictionaryEntryID: self.entry.id, expectedProfileLabel: self.entry.replacement)
            XCTFail("Profile write unexpectedly succeeded")
        } catch is CocoaError {}
        try FileManager.default.removeItem(at: self.fileURL)
        try FileManager.default.moveItem(at: backup, to: self.fileURL)
        let restored = await self.store.allProfiles()
        XCTAssertEqual(restored.flatMap(\.enrollments), [first.capture])
        let undone = try await self.worker.undoSavedCorrection(first.receipt)
        XCTAssertTrue(undone)
    }

    func testDidPersistCanSynchronouslyReenqueueTheSameHistoryRequest() async throws {
        let done = expectation(description: "Both models and their idempotent replays acknowledged")
        let keys = ["synthetic-gigaam", "parakeet-v3", "parakeet-v3", "synthetic-gigaam"]
        var receipts: [Receipt] = []
        @MainActor func enqueueNext() {
            let evidence = self.evidence(keys[receipts.count])
            let accepted = self.worker.enqueue(entry: self.entry,
                evidenceID: self.request,
                isValid: { true },
                didPersist: { receipt in
                    receipts.append(receipt)
                    if receipts.count < keys.count { enqueueNext() } else { done.fulfill() }
                },
                didFail: { XCTFail("Replay failed"); done.fulfill() },
                prepare: { evidence })
            guard accepted else {
                XCTFail("A completed request still occupies its queue slot")
                done.fulfill()
                return
            }
            XCTAssertFalse(self.worker.enqueue(entry: self.entry,
                evidenceID: self.request,
                isValid: { true },
                prepare: { XCTFail("Concurrent duplicate reached preparation"); return evidence }))
        }
        enqueueNext()
        await fulfillment(of: [done], timeout: 3)
        XCTAssertEqual(self.worker.pendingCount, 0)
        XCTAssertEqual(receipts.map(\.wasAlreadyPresent), [false, false, true, true])
        guard receipts.count == keys.count else { return }
        XCTAssertNotEqual(receipts[0].id, receipts[1].id)
        XCTAssertEqual(receipts[1].id, receipts[2].id)
        XCTAssertEqual(receipts[0].id, receipts[3].id)
        for duplicate in receipts.suffix(2) {
            let undone = try await self.worker.undoSavedCorrection(duplicate)
            XCTAssertFalse(undone)
        }
        XCTAssertEqual(self.warmed, ["synthetic-gigaam", "parakeet-v3"])
        let profiles = await self.store.allProfiles()
        let samples = profiles.flatMap(\.enrollments)
        XCTAssertEqual(samples.count, 2)
        XCTAssertEqual(Set(samples.compactMap(\.originalAudioID)), [receipts[0].id, receipts[1].id])
        for sample in samples {
            let audio = try await self.store.originalAudioSamples(for: sample, entryID: self.entry.id)
            XCTAssertEqual(audio, [0.25, -0.25])
        }
    }

    func testFailedReplacementExtractionPreservesPreviousAudioAndUndo() async throws {
        try await self.checkUnsuccessfulReplacement { _ in
            throw PronunciationDictionaryStoreError.inconsistentEnrollment
        }
    }

    func testWrongModelReplacementPreservesPreviousAudioAndUndo() async throws {
        try await self.checkUnsuccessfulReplacement { _ in
            .init(values: [1, 0], sourceFrameCount: 4, modelKey: "other-model")
        }
    }

    func testPreemptedReplacementRetriesWithoutRetiringPreviousAudio() async throws {
        var attempts = 0
        try await self.checkUnsuccessfulReplacement { [weak self] evidence in
            attempts += 1
            guard attempts == 1 else { throw PronunciationDictionaryStoreError.inconsistentEnrollment }
            self?.worker.cancelForRecording()
            XCTAssertTrue(Task.isCancelled)
            return .init(values: [1, 0], sourceFrameCount: 4, modelKey: evidence.modelKey)
        }
        XCTAssertEqual(attempts, 2)
    }

    func testStaleReplacementRevisionRetriesWithoutRetiringPreviousAudio() async throws {
        var attempts = 0
        let store = try XCTUnwrap(self.store)
        let destination = self.entry.id
        try await self.checkUnsuccessfulReplacement { evidence in
            attempts += 1
            guard attempts == 1 else { throw PronunciationDictionaryStoreError.inconsistentEnrollment }
            try await store.delete(dictionaryEntryID: destination)
            return .init(values: [1, 0], sourceFrameCount: 4, modelKey: evidence.modelKey)
        }
        XCTAssertEqual(attempts, 2)
    }

    func testBlockedReplacementAudioFilePreservesPreviousAudioAndUndo() async throws {
        let next = HistoryDictionaryAudioLearningService.sampleID(for: self.request, modelKey: "parakeet-v3")
        let blocker = self.directory.appendingPathComponent("pronunciation-audio/\(next).json")
        try await self.checkUnsuccessfulReplacement { evidence in
            // A directory cannot be replaced by an atomic file write. No permission changes.
            try FileManager.default.createDirectory(at: blocker, withIntermediateDirectories: false)
            return .init(values: [1, 0], sourceFrameCount: 4, modelKey: evidence.modelKey)
        }
        XCTAssertTrue(try blocker.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true)
    }

    func testSameIDReplacementWithInvalidInspectionPreservesPreviousAudioAndUndo() async throws {
        try await self.checkUnsuccessfulReplacement(sameRequest: true) { evidence in
            var capture = PronunciationEnrollmentCapture(values: [1, 0], sourceFrameCount: 4, modelKey: evidence.modelKey)
            capture.pendingInspection = DictionaryAudioInspection(
                samples: [0], recordedSampleCount: 1, frames: [], words: [], selectedStart: 0, selectedEnd: 0
            )
            return capture
        }
    }

    func testRejectedReplacementPreservesPreviousAudioAndUndo() async throws {
        try await self.checkUnsuccessfulReplacement(publishing: .rejected) { evidence in
            .init(values: [1, 0], sourceFrameCount: 4, modelKey: evidence.modelKey)
        }
    }

    func testRejectedSameIDReplacementPreservesPreviousAudioAndUndo() async throws {
        try await self.checkUnsuccessfulReplacement(sameRequest: true, publishing: .rejected) { evidence in
            .init(values: [1, 0], sourceFrameCount: 4, modelKey: evidence.modelKey)
        }
    }

    private func checkUnsuccessfulReplacement(
        sameRequest: Bool = false, publishing: DictionaryAudioLearningService.TargetPublication = .unchanged,
        extract: @escaping @MainActor (DictionaryLearningAudioEvidence) async throws -> PronunciationEnrollmentCapture
    ) async throws {
        let previous = SettingsStore.CustomDictionaryEntry(triggers: [], replacement: "Previous")
        let evidence = self.evidence("parakeet-v3")
        let saved = expectation(description: "First acoustic term saved")
        var receipt: Receipt?
        XCTAssertTrue(self.worker.enqueue(entry: previous,
            evidenceID: sameRequest ? self.request : UUID(),
            isValid: { true },
            isCurrentBeforePreparation: { true },
            publishTarget: { self.worker.publishHistoryTarget(previous) },
            didPersist: { receipt = $0; saved.fulfill() },
            prepare: { evidence }))
        await fulfillment(of: [saved], timeout: 3)
        let original = try XCTUnwrap(receipt)
        XCTAssertTrue(original.createdEntry)

        let originalProfiles = try Data(contentsOf: self.fileURL)
        let audioURL = self.directory.appendingPathComponent("pronunciation-audio/\(original.id).json")
        let originalAudio = try Data(contentsOf: audioURL)
        var attempted = false
        self.extract = { input in
            attempted = true
            return try await extract(input)
        }
        let replacement = try await self.save(evidence.modelKey, publishing: publishing)
        XCTAssertTrue(attempted)
        XCTAssertNil(replacement)
        XCTAssertEqual(self.worker.pendingCount, 0)
        XCTAssertEqual(self.warmed, [evidence.modelKey])
        XCTAssertEqual(self.worker.dictionaryEntries, [self.entry, previous])
        XCTAssertEqual(try Data(contentsOf: self.fileURL), originalProfiles)
        XCTAssertEqual(try Data(contentsOf: audioURL), originalAudio)
        let files = try FileManager.default.subpathsOfDirectory(atPath: self.directory.path).filter {
            let url = self.directory.appendingPathComponent($0)
            return try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
        }
        XCTAssertEqual(files.count, 2)
        let profiles = await self.store.allProfiles()
        let reopened = await PronunciationDictionaryStore(fileURL: self.fileURL).allProfiles()
        XCTAssertEqual(profiles, reopened)
        XCTAssertEqual(profiles.map(\.dictionaryEntryID), [previous.id])
        let sample = try XCTUnwrap(profiles.first?.enrollments.first)
        XCTAssertEqual(sample.originalAudioID, original.id)
        let clip = try await self.store.originalAudioSamples(for: sample, entryID: previous.id)
        XCTAssertEqual(clip, [0.25, -0.25])
        let undone = try await self.worker.undoSavedCorrection(original)
        XCTAssertTrue(undone)
        XCTAssertEqual(self.worker.dictionaryEntries, [self.entry])
    }

    func testSameIDReplacementFromDidPersistRetiresOnlyThePreviousWord() async throws {
        let previous = SettingsStore.CustomDictionaryEntry(triggers: [], replacement: "Previous")
        let evidence = self.evidence("parakeet-v3")
        let finished = expectation(description: "Worker passed the replacement")
        var receipts: [Receipt] = []
        XCTAssertTrue(self.worker.enqueue(entry: previous,
            evidenceID: self.request,
            isValid: { true },
            isCurrentBeforePreparation: { true },
            publishTarget: { self.worker.publishHistoryTarget(previous) },
            didPersist: { first in
                receipts.append(first)
                XCTAssertTrue(self.worker.enqueue(entry: self.entry,
                    evidenceID: self.request,
                    isValid: { true },
                    didPersist: { receipts.append($0) },
                    didFail: { XCTFail("Replacing the old word must not trigger a fallback") },
                    prepare: { evidence }))
                // Drain past a silently discarded replacement too.
                XCTAssertTrue(self.worker.enqueue(entry: self.entry,
                    evidenceID: UUID(),
                    isValid: { true },
                    prepare: { finished.fulfill(); return nil }))
            },
            prepare: { evidence }))
        await fulfillment(of: [finished], timeout: 3)
        XCTAssertEqual(receipts.map(\.entry), [previous, self.entry])
        XCTAssertEqual(self.worker.dictionaryEntries, [self.entry])
        XCTAssertEqual(self.warmed, [evidence.modelKey, evidence.modelKey])
        let profiles = await self.store.allProfiles()
        XCTAssertEqual(profiles.map(\.dictionaryEntryID), [self.entry.id])
        let sample = try XCTUnwrap(profiles.first?.enrollments.first)
        XCTAssertEqual(sample.originalAudioID, receipts.first?.id)
        let clip = try await self.store.originalAudioSamples(for: sample, entryID: self.entry.id)
        XCTAssertEqual(clip, [0.25, -0.25])
        let staleUndo = try await self.worker.undoSavedCorrection(XCTUnwrap(receipts.first))
        XCTAssertFalse(staleUndo)
        let undone = try await self.worker.undoSavedCorrection(XCTUnwrap(receipts.last))
        XCTAssertTrue(undone)
    }

    func testReturningToTheSameWordAndIDDoesNotReviveTheFirstReceipt() async throws {
        let other = SettingsStore.CustomDictionaryEntry(triggers: [], replacement: "Other")
        self.settings.customDictionaryEntries.append(other)
        let key = "parakeet-v3"
        let first = try await self.save(key)
        let second = try await self.save(key, entry: other)
        let final = try await self.save(key)
        let saved = try XCTUnwrap(final)
        XCTAssertEqual(saved.id, first?.id)
        XCTAssertEqual(saved.id, second?.id)
        XCTAssertFalse(saved.wasAlreadyPresent)
        for old in [first, second] {
            let stale = try await self.worker.undoSavedCorrection(XCTUnwrap(old))
            XCTAssertFalse(stale)
        }
        let reloaded = await PronunciationDictionaryStore(fileURL: self.fileURL).allProfiles()
        XCTAssertEqual(reloaded.map(\.dictionaryEntryID), [self.entry.id])
        let clip = try await self.store.originalAudioSamples(for: XCTUnwrap(reloaded.first?.enrollments.first), entryID: self.entry.id)
        XCTAssertEqual(clip, [0.25, -0.25])
        let undone = try await self.worker.undoSavedCorrection(saved)
        XCTAssertTrue(undone)
    }

    func testDifferentIDReplacementRetiresOnlyTheSameModelAndOccurrence() async throws {
        let other = SettingsStore.CustomDictionaryEntry(triggers: [], replacement: "Other")
        self.settings.customDictionaryEntries.append(other)
        let first = try await self.save("parakeet-v3")
        let alternate = try await self.save("synthetic-gigaam")
        let next = try await self.save("parakeet-v3", entry: other, request: UUID())
        let saved = try XCTUnwrap(next)
        XCTAssertNotEqual(first?.id, saved.id)
        let stale = try await self.worker.undoSavedCorrection(XCTUnwrap(first))
        XCTAssertFalse(stale)
        let reloaded = await PronunciationDictionaryStore(fileURL: self.fileURL).allProfiles()
        XCTAssertEqual(reloaded.first { $0.dictionaryEntryID == other.id }?.enrollments.first?.originalAudioID, saved.id)
        XCTAssertEqual(reloaded.filter { $0.dictionaryEntryID == self.entry.id }.map(\.modelKey), ["synthetic-gigaam"])
        let undone = try await self.worker.undoSavedCorrection(saved)
        XCTAssertTrue(undone)
        let remaining = await self.store.allProfiles()
        XCTAssertEqual(remaining.flatMap(\.enrollments).compactMap(\.originalAudioID), [try XCTUnwrap(alternate).id])
    }

    func testRejectedReplacementNeverNeedsToRecreateThePreviousAudio() async throws {
        let other = SettingsStore.CustomDictionaryEntry(triggers: [], replacement: "Other")
        self.settings.customDictionaryEntries.append(other)
        let evidence = self.evidence("synthetic")
        let first = try await self.save(evidence.modelKey)
        let original = try XCTUnwrap(first)
        let path = self.directory.appendingPathComponent("pronunciation-audio/\(original.id).json")
        let audio = try Data(contentsOf: path)
        let metadata = try Data(contentsOf: self.fileURL)
        let failed = expectation(description: "Replacement declined")
        let manager = FileManager.default
        XCTAssertTrue(self.worker.enqueue(entry: other,
            evidenceID: self.request,
            isValid: { true },
            publishTarget: {
                // A rejected submission must never have removed the user's first recording.
                if !manager.fileExists(atPath: path.path) {
                    try? manager.createDirectory(at: path, withIntermediateDirectories: false)
                }
                XCTAssertEqual(try? Data(contentsOf: path), audio)
                XCTAssertEqual(try? Data(contentsOf: self.fileURL), metadata)
                return .rejected
            },
            didPersist: { _ in XCTFail("A rejected sample was reported saved") },
            didFail: { failed.fulfill() },
            prepare: { evidence }))
        await fulfillment(of: [failed], timeout: 3)
        let subsequent = try await self.save("second")
        XCTAssertNotNil(subsequent)
        let reader = PronunciationDictionaryStore(fileURL: self.fileURL)
        let profiles = await reader.allProfiles()
        XCTAssertEqual(profiles.count, 2)
        XCTAssertTrue(profiles.allSatisfy { $0.dictionaryEntryID == self.entry.id })
        let capture = try XCTUnwrap(profiles.first { $0.modelKey == evidence.modelKey }?.enrollments.first)
        let samples = try await reader.originalAudioSamples(for: capture, entryID: self.entry.id)
        XCTAssertEqual(samples, [0.25, -0.25])
        XCTAssertEqual(try Data(contentsOf: path), audio)
    }

    func testProfileWriteFailureAfterApprovalRevokesOnlyTheProvisionalWord() async throws {
        for edit in [false, true] {
            let word = SettingsStore.CustomDictionaryEntry(triggers: [], replacement: "New")
            let modified = SettingsStore.CustomDictionaryEntry(id: word.id, triggers: ["manual"], replacement: word.replacement)
            let evidence = self.evidence("synthetic")
            let failed = expectation(description: "Failed publication finishes")
            XCTAssertTrue(self.worker.enqueue(entry: word,
                evidenceID: UUID(),
                isValid: { true },
                isCurrentBeforePreparation: { true },
                publishTarget: {
                    let result = self.worker.publishHistoryTarget(word)
                    if edit { self.settings.customDictionaryEntries = [self.entry, modified] }
                    do {
                        try FileManager.default.createDirectory(at: self.fileURL, withIntermediateDirectories: false)
                    } catch { XCTFail("Could not simulate blocked metadata write: \(error)") }
                    return result
                },
                didPublishTarget: { XCTFail("An unsuccessful write was announced") },
                didPersist: { _ in XCTFail("An unsuccessful write was acknowledged") },
                didFail: { failed.fulfill() },
                prepare: { evidence }))
            await fulfillment(of: [failed], timeout: 3)
            XCTAssertEqual(self.worker.dictionaryEntries, edit ? [self.entry, modified] : [self.entry])
            XCTAssertTrue(self.warmed.isEmpty)
            XCTAssertEqual(self.worker.pendingCount, 0)
            let audio = self.directory.appendingPathComponent("pronunciation-audio")
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: audio.path).isEmpty)
            try FileManager.default.removeItem(at: self.fileURL)
        }
        let next = try await self.save("synthetic")
        XCTAssertNotNil(next)
        let profiles = await PronunciationDictionaryStore(fileURL: self.fileURL).allProfiles()
        XCTAssertEqual(profiles.map(\.dictionaryEntryID), [self.entry.id])
    }

    func testFailedAppendRetainsAnUnrelatedManualEditWithoutLeavingAnEmptyWord() async throws {
        let failed = self.expectation(description: "Write failure")
        let entry = SettingsStore.CustomDictionaryEntry(triggers: [], replacement: "Other")
        let updated = SettingsStore.CustomDictionaryEntry(id: self.entry.id, triggers: ["edited"], replacement: self.entry.replacement)
        let evidence = self.evidence("synthetic")
        XCTAssertTrue(self.worker.enqueue(entry: entry,
            evidenceID: UUID(),
            isValid: { true },
            isCurrentBeforePreparation: { true },
            publishTarget: {
                let result = self.worker.publishHistoryTarget(entry)
                self.settings.customDictionaryEntries[0] = updated
                do {
                    try FileManager.default.createDirectory(at: self.fileURL, withIntermediateDirectories: false)
                } catch { XCTFail("Could not block the metadata destination: \(error)") }
                return result
            },
            didFail: { failed.fulfill() },
            prepare: { evidence }))
        await fulfillment(of: [failed], timeout: 3)
        XCTAssertEqual(self.worker.dictionaryEntries, [updated])
        XCTAssertTrue(self.warmed.isEmpty)
    }

    func testUnsupportedMetadataDoesNotLoopThroughTheExtractor() async throws {
        try FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
        let future = Data(#"{"version":2,"profiles":[]}"#.utf8)
        try future.write(to: self.fileURL)
        var attempts = 0
        self.extract = { sample in
            attempts += 1
            guard attempts == 1 else { throw PronunciationDictionaryStoreError.inconsistentEnrollment }
            return .init(values: [1, 0], sourceFrameCount: 2, modelKey: sample.modelKey)
        }
        let receipt = try await self.save("synthetic")
        XCTAssertNil(receipt)
        XCTAssertLessThanOrEqual(attempts, 1)
        XCTAssertEqual(self.worker.pendingCount, 0)
        XCTAssertTrue(self.warmed.isEmpty)
        XCTAssertEqual(try Data(contentsOf: self.fileURL), future)
    }

    func testFailedReplacementNeverRestoresAnExplicitlyUndoneSample() async throws {
        let other = SettingsStore.CustomDictionaryEntry(triggers: [], replacement: "Other")
        self.settings.customDictionaryEntries.append(other)
        let result = try await self.save("parakeet-v3")
        let previous = try XCTUnwrap(result)
        let worker = try XCTUnwrap(self.worker)
        self.extract = { evidence in
            let undone = try await worker.undoSavedCorrection(previous)
            XCTAssertTrue(undone)
            return .init(values: [1, 0], sourceFrameCount: 4, modelKey: evidence.modelKey)
        }
        let failed = try await self.save("parakeet-v3", publishing: .rejected, entry: other)
        XCTAssertNil(failed)
        let reloaded = await PronunciationDictionaryStore(fileURL: self.fileURL).allProfiles()
        XCTAssertTrue(reloaded.isEmpty)
        let files = try FileManager.default.contentsOfDirectory(atPath: self.directory.appendingPathComponent("pronunciation-audio").path)
        XCTAssertTrue(files.isEmpty)
        let again = try await self.worker.undoSavedCorrection(previous)
        XCTAssertFalse(again)
    }

    func testUndoDuringARejectedReplacementStillRemovesTheOldSample() async throws {
        let other = SettingsStore.CustomDictionaryEntry(triggers: [], replacement: "Other")
        self.settings.customDictionaryEntries.append(other)
        let result = try await self.save("parakeet-v3")
        let previous = try XCTUnwrap(result)
        let evidence = self.evidence("parakeet-v3")
        let worker = try XCTUnwrap(self.worker)
        let failed = expectation(description: "Replacement rejected")
        var undo: Task<Bool, Error>?
        XCTAssertTrue(worker.enqueue(entry: other,
            evidenceID: UUID(),
            isValid: { true },
            publishTarget: {
                // The new sample is on disk, the answer is no, and the user undoes the old one.
                undo = Task { try await worker.undoSavedCorrection(previous) }
                return .rejected
            },
            didFail: { failed.fulfill() },
            prepare: { evidence }))
        await fulfillment(of: [failed], timeout: 3)
        let undone = try await XCTUnwrap(undo).value
        XCTAssertTrue(undone)
        let reloaded = await PronunciationDictionaryStore(fileURL: self.fileURL).allProfiles()
        XCTAssertTrue(reloaded.isEmpty)
    }

    /// The second round starts an Undo while the worker still decides. Neither may wait for the other forever.
    func testReplacementByAWordThatAlreadyHoldsTheSpeechRetiresTheOldSample() async throws {
        let other = SettingsStore.CustomDictionaryEntry(triggers: [], replacement: "Other")
        self.settings.customDictionaryEntries.append(other)
        let kept = UUID()
        let evidence = self.evidence("parakeet-v3")
        let worker = try XCTUnwrap(self.worker)
        let inserted = try await self.store.learnOriginalAudio(
            entryID: other.id,
            label: other.replacement,
            evidenceID: kept,
            evidence: evidence,
            capture: .init(values: [1, 0], sourceFrameCount: 4, modelKey: evidence.modelKey),
            expectedRevision: self.store.revision(for: other.id)
        )
        XCTAssertTrue(inserted)
        for undoes in [false, true] {
            let first = try await self.save("parakeet-v3")
            let previous = try XCTUnwrap(first)
            let completed = expectation(description: "Replacement acknowledged")
            var receipt: Receipt?
            var undo: Task<Bool, Error>?
            XCTAssertTrue(worker.enqueue(entry: other,
                evidenceID: UUID(),
                isValid: { true },
                publishTarget: {
                    if undoes { undo = Task { try await worker.undoSavedCorrection(previous) } }
                    return .unchanged
                },
                didPersist: { receipt = $0; completed.fulfill() },
                didFail: { completed.fulfill() },
                prepare: { evidence }))
            await fulfillment(of: [completed], timeout: 3)
            XCTAssertEqual(receipt?.wasAlreadyPresent, true)
            _ = try await undo?.value
            let reloaded = await PronunciationDictionaryStore(fileURL: self.fileURL).allProfiles()
            XCTAssertEqual(reloaded.map(\.dictionaryEntryID), [other.id])
            XCTAssertEqual(reloaded.first?.enrollments.map(\.originalAudioID), [kept])
        }
    }

    func testWarmupInvalidationCannotSplitPublicationFromItsReceipt() async throws {
        self.settings.customDictionaryEntries = []
        let evidence = self.evidence("parakeet-v3")
        let finished = expectation(description: "Published the new target")
        var receipt: Receipt?
        XCTAssertTrue(self.worker.enqueue(entry: self.entry,
            evidenceID: self.request,
            isValid: { self.warmed.isEmpty },
            isCurrentBeforePreparation: { true },
            publishTarget: { self.worker.publishHistoryTarget(self.entry) },
            didPublishTarget: {
                XCTAssertTrue(self.warmed.isEmpty)
                XCTAssertEqual(receipt?.entry, self.entry)
                finished.fulfill()
            },
            didPersist: { receipt = $0 },
            didFail: { XCTFail("Published audio must not fall back") },
            prepare: { evidence }))
        await fulfillment(of: [finished], timeout: 3)
        XCTAssertEqual(self.warmed, [evidence.modelKey])
        let saved = try XCTUnwrap(receipt)
        XCTAssertTrue(saved.audioWasSaved)
        let profiles = await self.store.allProfiles()
        XCTAssertEqual(profiles.flatMap(\.enrollments).compactMap(\.originalAudioID), [saved.id])
        let undone = try await self.worker.undoSavedCorrection(saved)
        XCTAssertTrue(undone)
        XCTAssertTrue(self.worker.dictionaryEntries.isEmpty)
    }

    func testProfileSwitchInDidPersistSuppressesOldPublicationAndWarmup() async throws {
        self.settings.customDictionaryEntries = []
        let evidence = self.evidence("parakeet-v3")
        let next = try PrivateProfileStorage.proposed(context: nil, generation: UUID())
        let received = expectation(description: "Current guest received its receipt")
        XCTAssertTrue(self.worker.enqueue(entry: self.entry,
            evidenceID: self.request,
            isValid: { true },
            isCurrentBeforePreparation: { true },
            publishTarget: { self.worker.publishHistoryTarget(self.entry) },
            didPublishTarget: { XCTFail("Old target announced to the next guest") },
            didPersist: { receipt in
                XCTAssertTrue(receipt.isCurrent)
                PrivateProfileStorage.select(next)
                XCTAssertFalse(receipt.isCurrent)
                received.fulfill()
            },
            didFail: { XCTFail("The old guest's work must not fall back") },
            prepare: { evidence }))
        await fulfillment(of: [received], timeout: 3)
        XCTAssertTrue(self.warmed.isEmpty)
        XCTAssertEqual(self.worker.pendingCount, 0)
    }

    func testInvalidatedPublicationSuppressesBothCallbacksAndFallback() async throws {
        self.settings.customDictionaryEntries = []
        let evidence = self.evidence("parakeet-v3")
        let finished = expectation(description: "Worker passed the invalidated publication")
        var valid = true
        XCTAssertTrue(self.worker.enqueue(entry: self.entry,
            evidenceID: self.request,
            isValid: { valid },
            isCurrentBeforePreparation: { true },
            publishTarget: {
                let result = self.worker.publishHistoryTarget(self.entry)
                valid = false
                return result
            },
            didPublishTarget: { XCTFail("Stale target announced") },
            didPersist: { _ in XCTFail("Stale receipt delivered") },
            didFail: { XCTFail("Committed work triggered a fallback") },
            prepare: { evidence }))
        XCTAssertTrue(self.worker.enqueue(entry: self.entry,
            evidenceID: UUID(),
            isValid: { true },
            prepare: { finished.fulfill(); return nil }))
        await fulfillment(of: [finished], timeout: 3)
        XCTAssertFalse(valid)
        XCTAssertTrue(self.warmed.isEmpty)
        let profiles = await self.store.allProfiles()
        XCTAssertEqual(profiles.map(\.dictionaryEntryID), [self.entry.id])
    }

    func testRemovedWordCannotBeAnnouncedOrWarmedAfterAnApprovedSave() async {
        self.settings.customDictionaryEntries = []
        let evidence = self.evidence("synthetic-gigaam")
        let finished = expectation(description: "The following request saw no valid target")
        XCTAssertTrue(self.worker.enqueue(entry: self.entry,
            evidenceID: self.request,
            isValid: { true },
            isCurrentBeforePreparation: { true },
            publishTarget: {
                let result = self.worker.publishHistoryTarget(self.entry)
                self.settings.customDictionaryEntries = []
                return result
            },
            didPublishTarget: { XCTFail("A removed target must not be announced") },
            didPersist: { _ in XCTFail("A removed word cannot receive an active receipt") },
            didFail: { XCTFail("Committed work cannot fall back and recreate a removed word") },
            prepare: { evidence }))
        XCTAssertTrue(self.worker.enqueue(entry: self.entry,
            evidenceID: UUID(),
            isValid: { true },
            isCurrentBeforePreparation: { true },
            prepare: { finished.fulfill(); return nil }))
        await fulfillment(of: [finished], timeout: 3)
        XCTAssertTrue(self.worker.dictionaryEntries.isEmpty)
        XCTAssertTrue(self.warmed.isEmpty)
    }

    func testCancellationAtPublicationCannotRecreateARemovedDestination() async throws {
        self.settings.customDictionaryEntries = []
        let next = self.expectation(description: "The queue moved to the next approval")
        let evidence = self.evidence("synthetic")
        var confirmations = 0
        XCTAssertTrue(self.worker.enqueue(entry: self.entry,
            evidenceID: self.request,
            isValid: { true },
            isCurrentBeforePreparation: { true },
            publishTarget: {
                confirmations += 1
                let result = self.worker.publishHistoryTarget(self.entry)
                if confirmations == 1 {
                    self.settings.customDictionaryEntries = []
                    self.worker.cancelForRecording()
                }
                return result
            },
            didPersist: { _ in XCTFail("A removed destination was published") },
            didFail: { XCTFail("A revoked edit cannot offer a spelling fallback") },
            prepare: { evidence }))
        XCTAssertTrue(self.worker.enqueue(entry: self.entry,
            evidenceID: UUID(),
            isValid: { true },
            isCurrentBeforePreparation: { true },
            prepare: { next.fulfill(); return nil }))
        await fulfillment(of: [next], timeout: 3)
        XCTAssertEqual(confirmations, 1)
        XCTAssertTrue(self.worker.dictionaryEntries.isEmpty)
        XCTAssertTrue(self.warmed.isEmpty)
        let profiles = await PronunciationDictionaryStore(fileURL: self.fileURL).allProfiles()
        XCTAssertTrue(profiles.isEmpty)
    }

    func testRecordingPreemptionCanStillRetryAnUnchangedDestinationAfterConfirmation() async throws {
        let received = self.expectation(description: "The unchanged destination was saved")
        let evidence = self.evidence("synthetic")
        var attempts = 0
        XCTAssertTrue(self.worker.enqueue(entry: self.entry,
            evidenceID: self.request,
            isValid: { true },
            publishTarget: {
                attempts += 1
                if attempts == 1 { self.worker.cancelForRecording() }
                return .unchanged
            },
            didPersist: { _ in received.fulfill() },
            didFail: { XCTFail("An unchanged entry can be retried") },
            prepare: { evidence }))
        await fulfillment(of: [received], timeout: 3)
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(self.warmed, [evidence.modelKey])
        let profiles = await self.store.allProfiles()
        XCTAssertEqual(profiles.flatMap(\.enrollments).count, 1)
    }

    func testPreemptedPreparationReturningNilRetriesWithoutFallback() async {
        let evidence = self.evidence("parakeet-v3")
        let finished = expectation(description: "Preempted preparation resolved")
        var attempts = 0
        XCTAssertTrue(self.worker.enqueue(entry: self.entry,
            evidenceID: self.request,
            isValid: { true },
            didPersist: { _ in finished.fulfill() },
            didFail: { XCTFail("Recording preemption triggered a fallback"); finished.fulfill() },
            prepare: {
                attempts += 1
                if attempts == 1 {
                    self.worker.cancelForRecording()
                    XCTAssertTrue(Task.isCancelled)
                    return nil
                }
                return evidence
            }))
        await fulfillment(of: [finished], timeout: 3)
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(self.warmed, [evidence.modelKey])
        XCTAssertEqual(self.worker.pendingCount, 0)
    }

    func testExpiredPreparationCannotFailAfterReplacementOrDiscard() async {
        for discard in [false, true] {
            let worker = DictionaryAudioLearningService(store: self.store,
                settings: self.settings,
                lifetime: 0.1,
                canProcessHistory: { true })
            let gate = AsyncStream<Void>.makeStream()
            let finished = expectation(description: "Only the next request may report missing evidence")
            XCTAssertTrue(worker.enqueue(entry: self.entry,
                evidenceID: self.request,
                isValid: { true },
                didFail: { XCTFail("Late failure from a retired request") },
                prepare: {
                    // The expiry task cancels this wait after freeing the queue slot.
                    for await _ in gate.stream {}
                    XCTAssertTrue(Task.isCancelled)
                    XCTAssertEqual(worker.pendingCount, 0)
                    if discard { worker.discardPendingEvidence(self.request) }
                    XCTAssertTrue(worker.enqueue(entry: self.entry,
                        evidenceID: discard ? UUID() : self.request,
                        isValid: { true },
                        didFail: { finished.fulfill() },
                        prepare: { nil }))
                    return nil
                }))
            await fulfillment(of: [finished], timeout: 3)
            gate.continuation.finish()
            await worker.prepareForPrivateProfileTransition()
        }
    }

    func testDiscardBeforeWorkerStartSkipsRevokedPreparationAndKeepsReplacement() async throws {
        XCTAssertTrue(self.worker.enqueue(entry: self.entry,
            evidenceID: self.request,
            isValid: { true },
            didFail: { XCTFail("Discarded request triggered a fallback") },
            prepare: { XCTFail("Discarded request reached preparation"); return nil }))
        self.worker.discardPendingEvidence(self.request)
        let result = try await self.save("parakeet-v3")
        XCTAssertEqual(result?.historyRequestID, self.request)
        XCTAssertEqual(self.warmed, ["parakeet-v3"])
    }

    func testRetractionDuringPreparationPreservesSameIDReplacement() async throws {
        let entry = SettingsStore.CustomDictionaryEntry(triggers: ["existing"], replacement: "Pichi")
        self.settings.customDictionaryEntries = [entry]
        self.settings.automaticDictionaryLearningEnabled = true
        let edit = DictionaryAudioLearningService.HistoryEdit(entryID: self.recording,
            original: NSRange(location: 0, length: 5),
            approvalID: UUID(),
            requestID: self.request,
            history: nil)
        let sampleID = HistoryDictionaryAudioLearningService.sampleID(for: self.request, modelKey: "synthetic-gigaam")
        let saved = try XCTUnwrap(self.worker.saveCorrectionWithoutAudio(
            candidate: .init(heardText: "пиччи", correctedText: "Pichi"),
            evidenceID: sampleID,
            learnSpelling: true,
            history: edit,
            isValid: { true }))
        let done = expectation(description: "Replacement saved after retraction")
        let next = self.evidence("parakeet-v3", spelling: "existing")
        XCTAssertTrue(self.worker.enqueue(entry: saved.entry,
            evidenceID: self.request,
            isValid: { true },
            didPersist: { _ in XCTFail("Retracted audio acknowledged") },
            didFail: { XCTFail("Retracted approval triggered a fallback") },
            prepare: {
                let retracted = try await self.worker.retractHistoryApproval(edit)
                XCTAssertEqual(retracted?.id, saved.id)
                XCTAssertTrue(Task.isCancelled)
                XCTAssertTrue(self.worker.enqueue(entry: entry,
                    evidenceID: self.request,
                    isValid: { true },
                    didPersist: { _ in done.fulfill() },
                    prepare: { next }))
                // A revoked preparation can return no evidence instead of throwing cancellation.
                return nil
            }))
        await fulfillment(of: [done], timeout: 3)
        XCTAssertFalse(self.worker.ownsHistoryApproval(edit))
        XCTAssertEqual(self.worker.dictionaryEntries, [entry])
        XCTAssertEqual(self.warmed, [next.modelKey])
        let profiles = await self.store.allProfiles()
        XCTAssertEqual(profiles.map(\.modelKey), [next.modelKey])
    }

    func testOlderAudioSurvivesModelSwitchRejectedPublicationAndSuccessfulRetry() async throws {
        let original = self.evidence("synthetic-gigaam")
        let revision = await self.store.revision(for: self.entry.id)
        let inserted = try await self.store.learnOriginalAudio(
            entryID: self.entry.id,
            label: self.entry.replacement,
            evidenceID: self.request,
            evidence: original,
            capture: .init(values: [1, 0], sourceFrameCount: 4, modelKey: original.modelKey),
            expectedRevision: revision
        )
        XCTAssertTrue(inserted)
        let duplicate = try await self.save(original.modelKey)
        XCTAssertTrue(try XCTUnwrap(duplicate).wasAlreadyPresent)
        let rejected = try await self.save("parakeet-v3", publishing: .rejected)
        XCTAssertNil(rejected)
        XCTAssertTrue(self.warmed.isEmpty)
        let before = await self.store.allProfiles()
        XCTAssertEqual(before.flatMap(\.enrollments).compactMap(\.originalAudioID), [self.request])
        let accepted = try await self.save("parakeet-v3")
        XCTAssertFalse(try XCTUnwrap(accepted).wasAlreadyPresent)
        XCTAssertEqual(self.warmed, ["parakeet-v3"])
        let after = await self.store.allProfiles()
        XCTAssertEqual(after.first(where: { $0.modelKey == original.modelKey }), before.first)
        XCTAssertEqual(after.count, 2)
    }

    func testUndoAndRemovalKeepThePendingReplayOfANewerArtifact() async throws {
        func request(_ key: String) -> UUID {
            HistoryDictionaryAudioLearningService.requestID(identity: "same-fragment", model: "same-model", modelKey: key)
        }
        for undo in [false, true] {
            let previousKey = "old-\(undo)", nextKey = "new-\(undo)"
            let saved = expectation(description: "Previous sample saved")
            let previous = self.evidence(previousKey)
            var receipt: Receipt?
            XCTAssertTrue(self.worker.enqueue(entry: self.entry, evidenceID: request(previousKey), isValid: { true },
                didPersist: { receipt = $0; saved.fulfill() }, prepare: { previous }))
            await fulfillment(of: [saved], timeout: 3)
            let prior = try XCTUnwrap(receipt)
            let profiles = await self.store.allProfiles()
            let capture = try XCTUnwrap(profiles.first { $0.modelKey == previousKey }?.enrollments.first)
            await self.worker.pauseForForegroundAdmission()
            let ready = expectation(description: "New sample saved")
            let next = self.evidence(nextKey)
            XCTAssertTrue(self.worker.enqueue(entry: self.entry, evidenceID: request(nextKey), isValid: { true },
                didPersist: { _ in ready.fulfill() }, prepare: { next }))
            if undo {
                let undone = try await self.worker.undoSavedCorrection(prior)
                XCTAssertTrue(undone)
            } else {
                try await self.worker.removeSavedSample(capture, dictionaryEntryID: self.entry.id, expectedProfileLabel: self.entry.replacement)
            }
            XCTAssertEqual(self.worker.pendingCount, 1)
            self.worker.resumeAfterForegroundAdmission()
            await fulfillment(of: [ready], timeout: 3)
            let updated = await self.store.allProfiles()
            XCTAssertTrue(updated.contains { $0.modelKey == nextKey })
            XCTAssertFalse(updated.contains { $0.modelKey == previousKey })
        }
    }

    func testUndoCancelsAPendingRepeatOfTheSameHistoryApproval() async throws {
        let result = try await self.save("parakeet-v3")
        let saved = try XCTUnwrap(result)
        await self.worker.pauseForForegroundAdmission()
        let evidence = self.evidence("parakeet-v3")
        XCTAssertTrue(self.worker.enqueue(
            entry: self.entry,
            evidenceID: self.request,
            isValid: { true },
            prepare: { XCTFail("A revoked replay was prepared"); return evidence }
        ))
        let undone = try await self.worker.undoSavedCorrection(saved)
        XCTAssertTrue(undone)
        XCTAssertEqual(self.worker.pendingCount, 0)
        self.worker.resumeAfterForegroundAdmission()
        XCTAssertEqual(self.warmed, ["parakeet-v3"])
    }

    func testAutomaticApprovalKeepsItsIdentityAndStaleWorkCannotWarm() async throws {
        let completed = expectation(description: "Stale approval retired")
        let evidence = self.evidence("parakeet-v3")
        var valid = true
        let queued = self.worker.enqueue(
            entry: self.entry,
            evidenceID: self.request,
            explicitHistory: false,
            isValid: { true },
            isCurrentBeforePreparation: { true },
            publishTarget: { valid ? .unchanged : .rejected },
            didPersist: { _ in XCTFail("Rejected approval was published") },
            didFail: { completed.fulfill() },
            prepare: { valid = false; return evidence }
        )
        XCTAssertTrue(queued)
        await fulfillment(of: [completed], timeout: 3)
        XCTAssertTrue(self.warmed.isEmpty)
        let result = try await self.save("parakeet-v3", history: false)
        let saved = try XCTUnwrap(result)
        XCTAssertEqual(saved.id, self.request)
        XCTAssertNil(saved.historyRequestID)
        XCTAssertEqual(self.warmed, ["parakeet-v3"])
        let undone = try await self.worker.undoSavedCorrection(saved)
        XCTAssertTrue(undone)
        let remaining = await self.store.allProfiles()
        XCTAssertTrue(remaining.isEmpty)
    }
}
#endif
