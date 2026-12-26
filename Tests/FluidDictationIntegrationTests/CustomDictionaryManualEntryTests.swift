import AppKit
import AVFoundation
import Combine
import CryptoKit
import SQLite3
@testable import FluidVoice_Debug
import Foundation
import SwiftUI
import XCTest
#if arch(arm64)
import FluidAudio
#endif

extension CustomDictionaryManualEntryTests {
    private func sampleEvidence(recordingID: UUID = UUID(), modelKey: String = "parakeet-v3") -> DictionaryLearningAudioEvidence {
        DictionaryLearningAudioEvidence(recordingID: recordingID, modelKey: modelKey, observedText: "wurd",
            sourceWordRange: 0..<1, sourceSampleRange: 0..<4, focalSampleRange: 1..<3, samples: [0, 0.2, 0.3, 0])
    }

    private func saveSample(_ evidence: DictionaryLearningAudioEvidence, entry: SettingsStore.CustomDictionaryEntry,
                            store: PronunciationDictionaryStore, value: [Float] = [1, 0]) async throws {
        let revision = await store.revision(for: entry.id)
        try await store.learnOriginalAudio(entryID: entry.id, label: entry.replacement, evidenceID: UUID(), evidence: evidence,
            capture: .init(values: value, sourceFrameCount: 2, modelKey: evidence.modelKey), expectedRevision: revision)
    }

    func testDeletingSavedAudioRebuildsReferencesAndLastSampleKeepsTextRules() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("profiles.json")
        let store = PronunciationDictionaryStore(fileURL: url)
        let entry = SettingsStore.CustomDictionaryEntry(triggers: ["wurd"], replacement: "Word")
        let other = SettingsStore.CustomDictionaryEntry(triggers: [], replacement: "Other")
        let priorEntries = SettingsStore.shared.customDictionaryEntries
        defer { SettingsStore.shared.customDictionaryEntries = priorEntries; ASRService.invalidateDictionaryCache() }
        SettingsStore.shared.customDictionaryEntries = [entry, other]
        for vector: [Float] in [[1, 0], [0.8, 0.6], [0.6, 0.8]] {
            try await self.saveSample(self.sampleEvidence(), entry: entry, store: store, value: vector)
        }
        try await self.saveSample(self.sampleEvidence(), entry: other, store: store)
        let initial = await store.allProfiles()
        let before = try XCTUnwrap(initial.first { $0.dictionaryEntryID == entry.id })
        let unrelated = initial.filter { $0.dictionaryEntryID == other.id }
        let removed = before.enrollments[0]
        let oldKey = DictionaryNegativeEvidenceResolver.profileKey(before)
        let oldRevision = await store.revision(for: entry.id)
        try await store.removeSavedSample(removed, dictionaryEntryID: entry.id, expectedProfileLabel: entry.replacement)
        let after = await PronunciationDictionaryStore(fileURL: url).allProfiles()
        let kept = try XCTUnwrap(after.first { $0.dictionaryEntryID == entry.id })
        XCTAssertEqual(kept.enrollments, Array(before.enrollments.dropFirst()))
        XCTAssertTrue(kept.isEligibleForMatching)
        XCTAssertEqual(after.filter { $0.dictionaryEntryID == other.id }, unrelated)
        let newRevision = await store.revision(for: entry.id)
        XCTAssertNotEqual(newRevision, oldRevision)
        let newKey = DictionaryNegativeEvidenceResolver.profileKey(kept)
        XCTAssertNotEqual(newKey, oldKey)
        let audioURL = directory.appendingPathComponent("pronunciation-audio/\(try XCTUnwrap(removed.originalAudioID)).json")
        XCTAssertFalse(FileManager.default.fileExists(atPath: audioURL.path))
        do {
            _ = try await store.savedAudioSamples(for: removed, dictionaryEntryID: entry.id, expectedProfileLabel: entry.replacement)
            XCTFail("A stale browser cannot play the removed sample")
        } catch { XCTAssertEqual(error as? PronunciationDictionaryStoreError, .staleEvidence) }
        let playable = try await store.savedAudioSamples(for: kept.enrollments[0], dictionaryEntryID: entry.id, expectedProfileLabel: entry.replacement)
        XCTAssertEqual(playable, [0.2, 0.3])
        #if arch(arm64)
        var cache = FluidAudioProvider.TemporalReferenceCache()
        let frames = DictionaryMatchFrames(hiddenSize: 2, values: [1, 0])
        XCTAssertTrue(cache.insert([frames], for: oldKey))
        cache.retain(keys: [newKey])
        XCTAssertNil(cache[oldKey], "The old prepared reference must not be reused for the new profile")
        XCTAssertNil(cache[newKey])
        let references = DictionaryPronunciationReferences.make(profiles: [kept])
        XCTAssertEqual(references.count, 2)
        XCTAssertEqual(references.map(\.embedding.values), kept.enrollments.map(\.values))
        #endif
        for capture in kept.enrollments {
            try await store.removeSavedSample(capture, dictionaryEntryID: entry.id, expectedProfileLabel: entry.replacement)
        }
        let final = await PronunciationDictionaryStore(fileURL: url).allProfiles()
        XCTAssertEqual(final, unrelated, "Only the emptied acoustic profile disappears")
        XCTAssertEqual(SettingsStore.shared.customDictionaryEntries, [entry, other])
        ASRService.invalidateDictionaryCache()
        XCTAssertEqual(ASRService.applyCustomDictionary("wurd"), "Word")
    }

    func testDeletingManualReferenceRecomputesCalibrationFromRemainingSamples() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PronunciationDictionaryStore(fileURL: directory.appendingPathComponent("profiles.json"))
        let id = UUID()
        let captures = [[Float](arrayLiteral: 1, 0), [1, 0], [1, 0], [0.6, 0.8]].map {
            PronunciationEnrollmentCapture(values: $0, sourceFrameCount: 2, modelKey: "parakeet-v3",
                edgeEmbedding: $0, edgeFrameCount: 2)
        }
        try await store.upsert(dictionaryEntryID: id, label: "Word", modelKey: "parakeet-v3", enrollments: captures)
        let profiles = await store.allProfiles()
        let before = try XCTUnwrap(profiles.first)
        let original = try XCTUnwrap(before.edgeCalibration(enabled: true))
        XCTAssertGreaterThan(original.center[1], 0)
        try await store.removeSavedSample(captures[3], dictionaryEntryID: id, expectedProfileLabel: "Word")
        let updated = await store.allProfiles()
        let calibration = try XCTUnwrap(updated.first?.edgeCalibration(enabled: true))
        XCTAssertEqual(calibration.center, [1, 0])
        XCTAssertEqual(calibration.baseline, 1)
    }

    func testCancelledOrFailedSampleDeletionDoesNotChangeStorageOrRevision() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("profiles.json")
        let store = PronunciationDictionaryStore(fileURL: url)
        let entry = SettingsStore.CustomDictionaryEntry(triggers: [], replacement: "Word")
        try await self.saveSample(self.sampleEvidence(), entry: entry, store: store)
        let profiles = await store.allProfiles()
        let capture = try XCTUnwrap(profiles.first?.enrollments.first)
        let revision = await store.revision(for: entry.id)
        let data = try Data(contentsOf: url)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await store.removeSavedSample(capture, dictionaryEntryID: entry.id, expectedProfileLabel: entry.replacement)
        }
        do { try await cancelled.value; XCTFail("Cancellation must stop before the commit") }
        catch is CancellationError {} catch { XCTFail("Unexpected error: \(error)") }
        XCTAssertEqual(try Data(contentsOf: url), data)
        // A directory at the atomic destination deterministically rejects the write.
        try FileManager.default.removeItem(at: url)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        do {
            try await store.removeSavedSample(capture, dictionaryEntryID: entry.id, expectedProfileLabel: entry.replacement)
            XCTFail("An unwritable metadata destination must reject deletion")
        } catch {}
        let unchanged = await store.allProfiles()
        let unchangedRevision = await store.revision(for: entry.id)
        XCTAssertEqual(unchanged, profiles)
        XCTAssertEqual(unchangedRevision, revision)
        let audio = try await store.savedAudioSamples(for: capture, dictionaryEntryID: entry.id, expectedProfileLabel: entry.replacement)
        XCTAssertEqual(audio, [0.2, 0.3])
        try FileManager.default.removeItem(at: url)
        try data.write(to: url, options: .atomic)
    }

    func testCompensatingAudioRemovalInvalidatesOnlyAffectedWordRevision() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PronunciationDictionaryStore(fileURL: directory.appendingPathComponent("profiles.json"))
        let entry = SettingsStore.CustomDictionaryEntry(triggers: [], replacement: "Word")
        let otherID = UUID()
        let evidence = self.sampleEvidence()
        try await self.saveSample(evidence, entry: entry, store: store)
        let profiles = await store.allProfiles()
        let id = try XCTUnwrap(profiles.first?.enrollments.first?.originalAudioID)
        let revision = await store.revision(for: entry.id)
        let otherRevision = await store.revision(for: otherID)
        // Rollback must still work in a cancelled learning task.
        let rollback = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await store.removeOriginalAudio(evidenceID: id)
        }
        try await rollback.value
        let current = await store.revision(for: entry.id)
        let otherCurrent = await store.revision(for: otherID)
        XCTAssertNotEqual(current, revision)
        XCTAssertEqual(otherCurrent, otherRevision)
        do {
            try await store.learnOriginalAudio(entryID: entry.id, label: entry.replacement, evidenceID: UUID(), evidence: evidence,
                capture: .init(values: [1, 0], sourceFrameCount: 2, modelKey: evidence.modelKey), expectedRevision: revision)
            XCTFail("A stale extraction must not resurrect the removed enrollment")
        } catch { XCTAssertEqual(error as? PronunciationDictionaryStoreError, .staleEvidence) }
        let empty = await store.allProfiles()
        XCTAssertTrue(empty.isEmpty)
    }

    func testSampleBrowserDeletionRejectsDuplicateOccurrenceAndKeepsGoodPendingSamples() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PronunciationDictionaryStore(fileURL: directory.appendingPathComponent("profiles.json"))
        let entry = SettingsStore.CustomDictionaryEntry(triggers: ["wurd"], replacement: "Word")
        let other = SettingsStore.CustomDictionaryEntry(triggers: [], replacement: "Other")
        let evidence = self.sampleEvidence()
        try await self.saveSample(evidence, entry: entry, store: store)
        let profiles = await store.allProfiles()
        let capture = try XCTUnwrap(profiles.first?.enrollments.first)
        var idle = false
        let persisted = expectation(description: "Good pending pronunciations and fresh post-delete correction saved")
        persisted.expectedFulfillmentCount = 3
        let worker = DictionaryAudioLearningService(store: store,
            extract: { .init(values: [1, 0], sourceFrameCount: 2, modelKey: $0.modelKey) },
            canProcess: { idle }, canProcessHistory: { idle }, isCurrent: { _ in true })
        // A different approval UUID for the same occurrence must also be discarded.
        XCTAssertTrue(worker.enqueue(entry: entry, evidenceID: UUID(), isValid: { true }, prepare: { evidence }))
        let pendingGood = self.sampleEvidence()
        XCTAssertTrue(worker.enqueue(entry: entry, evidenceID: UUID(), isValid: { true }, didPersist: { _ in persisted.fulfill() }, prepare: { pendingGood }))
        let otherEvidence = self.sampleEvidence()
        XCTAssertTrue(worker.enqueue(entry: other, evidenceID: UUID(), isValid: { true }, didPersist: { _ in persisted.fulfill() }, prepare: { otherEvidence }))
        try await worker.removeSavedSample(capture, dictionaryEntryID: entry.id, expectedProfileLabel: entry.replacement)
        XCTAssertEqual(worker.pendingCount, 3, "Deferred occurrences are resolved before deciding whether they were removed")
        let empty = await store.allProfiles()
        XCTAssertTrue(empty.isEmpty)
        // A later deliberate re-approval of the exact occurrence is new work,
        // unlike the duplicate approval admitted before the deletion.
        let fresh = evidence
        XCTAssertTrue(worker.enqueue(entry: entry, evidenceID: UUID(), isValid: { true }, didPersist: { _ in persisted.fulfill() }, prepare: { fresh }))
        idle = true
        worker.activityDidEnd()
        await fulfillment(of: [persisted], timeout: 2)
        await worker.prepareForPrivateProfileTransition()
        let learned = await store.allProfiles()
        XCTAssertEqual(Set(learned.map(\.dictionaryEntryID)), [entry.id, other.id])
        let target = try XCTUnwrap(learned.first { $0.dictionaryEntryID == entry.id })
        XCTAssertEqual(target.enrollments.map(\.sourceRecordingID), [pendingGood.recordingID, fresh.recordingID])
    }

    func testSampleBrowserDeletionJoinsActiveExtractorBeforeRemovingItsWord() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PronunciationDictionaryStore(fileURL: directory.appendingPathComponent("profiles.json"))
        let entry = SettingsStore.CustomDictionaryEntry(triggers: [], replacement: "Word")
        let evidence = self.sampleEvidence()
        try await self.saveSample(evidence, entry: entry, store: store)
        let profiles = await store.allProfiles()
        let capture = try XCTUnwrap(profiles.first?.enrollments.first)
        let started = expectation(description: "Extraction started")
        let joined = expectation(description: "Extraction cancelled and joined")
        let prepared = expectation(description: "Revoked occurrence checked again without encoding")
        prepared.expectedFulfillmentCount = 2
        let gate = DictionarySampleDeletionGate(started: started, joined: joined)
        let worker = DictionaryAudioLearningService(store: store, extract: { try await gate.extract($0) },
            canProcess: { true }, canProcessHistory: { true }, isCurrent: { _ in true })
        XCTAssertTrue(worker.enqueue(entry: entry, evidenceID: UUID(), isValid: { true }, prepare: { prepared.fulfill(); return evidence }))
        await fulfillment(of: [started], timeout: 2)
        try await worker.removeSavedSample(capture, dictionaryEntryID: entry.id, expectedProfileLabel: entry.replacement)
        await fulfillment(of: [joined, prepared], timeout: 2)
        XCTAssertEqual(worker.pendingCount, 0)
        let deleted = await store.allProfiles()
        XCTAssertTrue(deleted.isEmpty)
        await worker.prepareForPrivateProfileTransition()
    }

    func testSampleDeletionRevocationBudgetRetiresOnlyOverloadedWordsPendingWork() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PronunciationDictionaryStore(fileURL: directory.appendingPathComponent("profiles.json"))
        let entry = SettingsStore.CustomDictionaryEntry(triggers: [], replacement: "Word")
        let other = SettingsStore.CustomDictionaryEntry(triggers: [], replacement: "Other")
        let worker = DictionaryAudioLearningService(store: store, canProcess: { false }, canProcessHistory: { false }, isCurrent: { _ in true })
        let pending = self.sampleEvidence()
        XCTAssertTrue(worker.enqueue(entry: entry, evidenceID: UUID(), isValid: { true }, prepare: { pending }))
        XCTAssertTrue(worker.enqueue(entry: other, evidenceID: UUID(), isValid: { true }, prepare: { pending }))
        for index in 0..<129 {
            try await self.saveSample(self.sampleEvidence(), entry: entry, store: store)
            let profiles = await store.allProfiles()
            let capture = try XCTUnwrap(profiles.first?.enrollments.first)
            try await worker.removeSavedSample(capture, dictionaryEntryID: entry.id, expectedProfileLabel: entry.replacement)
            XCTAssertEqual(worker.pendingCount, index < 128 ? 2 : 1)
        }
        await worker.prepareForPrivateProfileTransition()
    }

    func testCancelledAndFailedSampleBrowserDeletionRetainsPendingLearning() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("profiles.json")
        let store = PronunciationDictionaryStore(fileURL: url)
        let entry = SettingsStore.CustomDictionaryEntry(triggers: [], replacement: "Word")
        try await self.saveSample(self.sampleEvidence(), entry: entry, store: store)
        let profiles = await store.allProfiles()
        let capture = try XCTUnwrap(profiles.first?.enrollments.first)
        let saved = expectation(description: "Pending learning resumes after failed deletion")
        var idle = false
        let worker = DictionaryAudioLearningService(store: store,
            extract: { .init(values: [1, 0], sourceFrameCount: 2, modelKey: $0.modelKey) },
            canProcess: { idle }, canProcessHistory: { idle }, isCurrent: { _ in true })
        let evidence = self.sampleEvidence()
        XCTAssertTrue(worker.enqueue(entry: entry, evidenceID: UUID(), isValid: { true },
            didPersist: { _ in saved.fulfill() }, prepare: { evidence }))
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await worker.removeSavedSample(capture, dictionaryEntryID: entry.id, expectedProfileLabel: entry.replacement)
        }
        do { try await cancelled.value; XCTFail("Cancelled deletion must not commit") }
        catch is CancellationError {} catch { XCTFail("Unexpected error: \(error)") }
        XCTAssertEqual(worker.pendingCount, 1)
        let data = try Data(contentsOf: url)
        try FileManager.default.removeItem(at: url)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        do {
            try await worker.removeSavedSample(capture, dictionaryEntryID: entry.id, expectedProfileLabel: entry.replacement)
            XCTFail("Failed deletion must not discard admitted work")
        } catch {}
        XCTAssertEqual(worker.pendingCount, 1)
        try FileManager.default.removeItem(at: url)
        try data.write(to: url, options: .atomic)
        idle = true
        worker.activityDidEnd()
        await fulfillment(of: [saved], timeout: 2)
        await worker.prepareForPrivateProfileTransition()
        let updated = await store.allProfiles()
        XCTAssertEqual(updated.first?.enrollments.count, 2)
        XCTAssertTrue(updated.first?.enrollments.contains(capture) == true)
    }

    func testFailedSampleBrowserDeletionPreservesUndoOwnership() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("profiles.json")
        let store = PronunciationDictionaryStore(fileURL: url)
        let entry = SettingsStore.CustomDictionaryEntry(triggers: [], replacement: "Word")
        let previous = SettingsStore.shared.customDictionaryEntries
        defer { SettingsStore.shared.customDictionaryEntries = previous; ASRService.invalidateDictionaryCache() }
        SettingsStore.shared.customDictionaryEntries = []
        let saved = expectation(description: "New correction published")
        var receipt: DictionaryAudioLearningService.SavedCorrection?
        let worker = DictionaryAudioLearningService(store: store,
            extract: { .init(values: [1, 0], sourceFrameCount: 2, modelKey: $0.modelKey) },
            canProcess: { true }, canProcessHistory: { true }, isCurrent: { _ in true })
        let evidence = self.sampleEvidence()
        XCTAssertTrue(worker.enqueue(entry: entry, evidenceID: UUID(), isValid: { true }, publishTarget: {
            SettingsStore.shared.customDictionaryEntries.append(entry)
            return .created
        }, didPersist: { receipt = $0; saved.fulfill() }, prepare: { evidence }))
        await fulfillment(of: [saved], timeout: 2)
        let profiles = await store.allProfiles()
        let capture = try XCTUnwrap(profiles.first?.enrollments.first)
        let data = try Data(contentsOf: url)
        try FileManager.default.removeItem(at: url)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        do {
            try await worker.removeSavedSample(capture, dictionaryEntryID: entry.id, expectedProfileLabel: entry.replacement)
            XCTFail("Failed persistence must retain the original correction's Undo ownership")
        } catch {}
        try FileManager.default.removeItem(at: url)
        try data.write(to: url, options: .atomic)
        let undone = try await worker.undoSavedCorrection(try XCTUnwrap(receipt))
        XCTAssertTrue(undone)
        XCTAssertFalse(SettingsStore.shared.customDictionaryEntries.contains(entry))
        await worker.prepareForPrivateProfileTransition()
    }
}

private actor DictionarySampleDeletionGate {
    private let started: XCTestExpectation
    private let joined: XCTestExpectation
    private var continuation: CheckedContinuation<PronunciationEnrollmentCapture, Error>?
    private var cancelled = false

    init(started: XCTestExpectation, joined: XCTestExpectation) { self.started = started; self.joined = joined }

    func extract(_ evidence: DictionaryLearningAudioEvidence) async throws -> PronunciationEnrollmentCapture {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if self.cancelled { continuation.resume(throwing: CancellationError()); return }
                self.continuation = continuation
                self.started.fulfill()
            }
        } onCancel: { Task { await self.cancel() } }
    }

    private func cancel() {
        guard !self.cancelled else { return }
        self.cancelled = true
        self.continuation?.resume(throwing: CancellationError())
        self.continuation = nil
        self.joined.fulfill()
    }
}

@MainActor
final class CustomDictionaryManualEntryTests: XCTestCase {
    func testSelectableHistoryTextTracksItsFinalWidthAcrossResize() async throws {
        let text = NSAttributedString(
            string: String(repeating: "Открой модель гигам и проверь качество распознавания. ", count: 3),
            attributes: [.font: NSFont.systemFont(ofSize: 16)]
        )
        let host = NSHostingView(rootView: DictionarySelectableTranscript(text: text, onCorrect: { _ in })
            .frame(maxWidth: .infinity, alignment: .leading))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 500),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.orderOut(nil) }
        func transcript(in view: NSView) -> DictionarySelectableTextView? {
            if let value = view as? DictionarySelectableTextView { return value }
            return view.subviews.lazy.compactMap { transcript(in: $0) }.first
        }
        for width in [320.0, 900.0, 360.0] {
            window.setContentSize(NSSize(width: width, height: 500))
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(50))
            host.layoutSubtreeIfNeeded()
            let view = try XCTUnwrap(transcript(in: host))
            let container = try XCTUnwrap(view.textContainer)
            let manager = try XCTUnwrap(view.layoutManager)
            manager.ensureLayout(for: container)
            XCTAssertTrue(container.widthTracksTextView)
            XCTAssertEqual(container.containerSize.width, view.bounds.width, accuracy: 1)
            XCTAssertLessThanOrEqual(manager.usedRect(for: container).height, view.bounds.height + 1)
        }
    }

    func testAcousticCorrectionDoesNotGloballyReplaceAnotherValidTerm() {
        let triggers = DictionaryTrainingSpellingPolicy.exactTriggers(
            accepted: ["BIMCheck"], manuallyConfirmed: [], acousticCorrection: true
        )
        let entries = CustomDictionaryTrainingMerge.mergedEntries(
            current: [], replacement: "AI Enablement", triggers: triggers, savePronunciation: true
        )
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries[0].triggers, ["ai enablement"])
        self.withRestoredDictionary(entries) {
            XCTAssertEqual(ASRService.applyCustomDictionary("Review BIMCheck and AI Enablement."), "Review BIMCheck and AI Enablement.")
        }
        let explicit = DictionaryTrainingSpellingPolicy.exactTriggers(
            accepted: ["BIMCheck"], manuallyConfirmed: ["BIMCheck"], acousticCorrection: true
        )
        XCTAssertEqual(explicit, ["BIMCheck"])
    }

    // Keep these tests independent of a saved pronunciation preference.
    private var priorSharedFeaturesFlag: Any?

    override func setUp() {
        super.setUp()
        self.priorSharedFeaturesFlag = UserDefaults.standard.object(forKey: "DictionarySharedFeatureMatcherEnabled")
        UserDefaults.standard.set(true, forKey: "DictionarySharedFeatureMatcherEnabled")
    }

    override func tearDown() {
        UserDefaults.standard.set(self.priorSharedFeaturesFlag, forKey: "DictionarySharedFeatureMatcherEnabled")
        super.tearDown()
    }

    func testPronunciationDefaultsOnWithoutEnablingDiagnosticsAndPreservesOff() {
        let defaults = UserDefaults.standard
        let keys = [
            "DictionarySharedFeatureMatcherEnabled", "DictionaryPronunciationGeneration",
            "DictionaryPronunciationDebugCapture", "DictionaryNegativeLearningEnabled", "DictionaryNegativeComparisonEnabled",
        ]
        let savedPreferences = keys.map { defaults.object(forKey: $0) }
        defer {
            for (key, value) in zip(keys, savedPreferences) {
                defaults.set(value, forKey: key)
            }
        }
        for key in keys {
            defaults.removeObject(forKey: key)
        }

        XCTAssertTrue(DictionaryMatcherExperiment.sharedFeaturesEnabled)
        XCTAssertTrue(DictionaryMatcherExperiment.positiveEnabled)
        XCTAssertTrue(DictionaryMatcherExperiment.needsFrames)
        XCTAssertFalse(DictionaryPronunciationExperiment.captureEnabled)
        // Negative learning and comparison default on since #151 (28ef7efe): explicit rejections must feed negative examples.
        XCTAssertTrue(DictionaryMatcherExperiment.collectNegatives)
        XCTAssertTrue(DictionaryMatcherExperiment.compareNegatives)

        // A saved Off choice for either negative preference is preserved over the default.
        defaults.set(false, forKey: keys[3])
        defaults.set(false, forKey: keys[4])
        XCTAssertFalse(DictionaryMatcherExperiment.collectNegatives)
        XCTAssertFalse(DictionaryMatcherExperiment.compareNegatives)
        defaults.removeObject(forKey: keys[3])
        defaults.removeObject(forKey: keys[4])

        let defaultGeneration = DictionaryMatcherExperiment.generation
        DictionaryMatcherExperiment.setEnabled(true)
        XCTAssertEqual(DictionaryMatcherExperiment.generation, defaultGeneration)

        DictionaryMatcherExperiment.setEnabled(false)
        XCTAssertEqual(defaults.object(forKey: keys[0]) as? Bool, false)
        XCTAssertFalse(DictionaryMatcherExperiment.sharedFeaturesEnabled)
        XCTAssertFalse(DictionaryMatcherExperiment.needsFrames)
        let disabledGeneration = DictionaryMatcherExperiment.generation
        XCTAssertNotEqual(disabledGeneration, defaultGeneration)
        DictionaryMatcherExperiment.setEnabled(false)
        XCTAssertEqual(DictionaryMatcherExperiment.generation, disabledGeneration)

        DictionaryMatcherExperiment.setEnabled(true)
        XCTAssertEqual(defaults.object(forKey: keys[0]) as? Bool, true)
        XCTAssertTrue(DictionaryMatcherExperiment.sharedFeaturesEnabled)
        XCTAssertNotEqual(DictionaryMatcherExperiment.generation, disabledGeneration)
        XCTAssertFalse(DictionaryPronunciationExperiment.captureEnabled)
        XCTAssertTrue(DictionaryMatcherExperiment.collectNegatives)
        XCTAssertTrue(DictionaryMatcherExperiment.compareNegatives)

        // Turning pronunciation Off still disables negative collection and comparison.
        DictionaryMatcherExperiment.setEnabled(false)
        XCTAssertFalse(DictionaryMatcherExperiment.collectNegatives)
        XCTAssertFalse(DictionaryMatcherExperiment.compareNegatives)
    }

    func testTrainingRestartWaitsBeforeStartingAndClearsWaitingState() async {
        let restart = DictionaryTrainingRestart()
        let started = expectation(description: "Next example starts after the break")
        var calls = 0
        let notBefore = ContinuousClock.now.advanced(by: .milliseconds(80))
        restart.schedule(delay: .milliseconds(80), canContinue: { true }) {
            XCTAssertGreaterThanOrEqual(ContinuousClock.now, notBefore)
            calls += 1
            started.fulfill()
        }
        XCTAssertTrue(restart.isWaiting)
        XCTAssertEqual(calls, 0)
        await fulfillment(of: [started], timeout: 1)
        XCTAssertEqual(calls, 1)
        XCTAssertFalse(restart.isWaiting)
    }

    func testCancelledAndSupersededTrainingRestartsCannotStartCapture() async {
        let restart = DictionaryTrainingRestart()
        let stale = expectation(description: "Cancelled examples cannot restart")
        stale.isInverted = true
        for _ in 0..<10 {
            restart.schedule(delay: .milliseconds(30), canContinue: { true }) { stale.fulfill() }
        }
        restart.cancel()
        XCTAssertFalse(restart.isWaiting)
        let current = expectation(description: "Only the current example starts")
        restart.schedule(delay: .milliseconds(20), canContinue: { true }) { current.fulfill() }
        await fulfillment(of: [current, stale], timeout: 0.15)
        XCTAssertFalse(restart.isWaiting)
    }

    func testTrainingRestartRechecksWhetherThePageStillWantsCapture() async {
        let restart = DictionaryTrainingRestart()
        var canContinue = true
        let stopped = expectation(description: "Changed word cannot restart the old capture")
        stopped.isInverted = true
        restart.schedule(delay: .milliseconds(20), canContinue: { canContinue }) { stopped.fulfill() }
        canContinue = false
        await fulfillment(of: [stopped], timeout: 0.1)
        XCTAssertFalse(restart.isWaiting)
    }

    func testSplitWordsRemainValidVoiceTrainingCorrections() async {
        let result = await VoiceTrainingAliasFilter.filter(["fluid voice", "john turner", "there", "the"])
        XCTAssertEqual(result.accepted, ["fluid voice", "john turner"])
        XCTAssertEqual(result.rejected, ["there", "the"])
    }

    func testOnlyExplicitManualSpellingsBypassTheBasicWordGuard() async {
        let result = await VoiceTrainingAliasFilter.filter(["the", "and", "fluid voice"], manuallyConfirmed: ["the", "absent"])
        XCTAssertEqual(result.accepted, ["the", "fluid voice"])
        XCTAssertEqual(result.rejected, ["and"])
        let invalid = await VoiceTrainingAliasFilter.filter(["", String(repeating: "x", count: 161)], manuallyConfirmed: ["", String(repeating: "x", count: 161)])
        XCTAssertTrue(invalid.accepted.isEmpty)
    }

    func testDictionaryListFillsThePageWhenResizing() throws {
        let unexpected = { XCTFail("Resizing the dictionary triggered an action") }
        let page = DictionaryHomeList(
            entries: [.init(triggers: ["long alternative spelling", "another alternate spelling", "alternative"], replacement: "Example correction", caseSensitive: true)],
            notice: nil,
            actions: .init(
                addWord: unexpected,
                edit: { _ in unexpected() },
                delete: { _ in unexpected() },
                importDictionary: unexpected,
                exportDictionary: unexpected,
                openCustomWords: unexpected
            ),
            isCustomWordsPresented: .constant(false),
            customWords: { EmptyView() }
        )
        let host = NSHostingView(rootView: page)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 460),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.contentView = host
        func scrollView(in view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView { return scroll }
            return view.subviews.lazy.compactMap { scrollView(in: $0) }.first
        }
        for width: CGFloat in [480, 879, 880, 881, 1156, 1512, 480] {
            window.setContentSize(NSSize(width: width, height: 460))
            host.layoutSubtreeIfNeeded()
            let list = try XCTUnwrap(scrollView(in: host))
            let bounds = list.convert(list.bounds, to: host)
            XCTAssertEqual(bounds.width, width, accuracy: 1)
            XCTAssertEqual(bounds.midX, width / 2, accuracy: 1)
        }
    }

    func testTrainingPauseAndVisibleSpellingsRenderWithoutInvokingActions() async throws {
        let entries = SettingsStore.shared.customDictionaryEntries
        var actions = 0
        for phase in ["starting", "listening", "processing", "waiting"] {
            for width in [420.0, 900.0] {
                for scheme in [ColorScheme.light, .dark] {
                    let view = DictionaryWordWizard(
                        word: .constant(width < 500 ? "Supercalifragilisticexpialidocious" : "FluidVoice"),
                        step: .recording,
                        count: 1,
                        heard: "fluid voice",
                        variants: ["fluid voice", "fluid boys"],
                        busy: phase != "listening",
                        recording: phase == "listening" || phase == "starting",
                        processing: phase == "processing",
                        starting: phase == "starting",
                        error: nil,
                        voiceSupported: true,
                        alreadyCorrect: false,
                        savedWord: "",
                        onContinue: { actions += 1 },
                        onRecord: { actions += 1 },
                        onSave: { actions += 1 },
                        onBack: { actions += 1 },
                        onNewWord: { actions += 1 },
                        onManual: { actions += 1 },
                        onPracticeMore: { actions += 1 },
                        automaticCaptureActive: true,
                        waiting: phase == "waiting",
                        onPauseRecording: { actions += 1 },
                        onAddSpelling: { _ in actions += 1; return nil },
                        onRemoveSpelling: { _ in actions += 1 }
                    )
                    .padding(20).frame(width: width)
                    .background(scheme == .dark ? Color(white: 0.12) : Color(white: 0.96))
                    .appTheme(.adaptive(accent: FluidBrandColors.blue, colorScheme: scheme))
                    .environment(\.colorScheme, scheme)
                    let host = NSHostingView(rootView: view)
                    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 1100), styleMask: [.titled], backing: .buffered, defer: false)
                    window.contentView = host
                    window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
                    window.orderFrontRegardless()
                    try await Task.sleep(for: .milliseconds(100))
                    host.layoutSubtreeIfNeeded()
                    let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                    host.cacheDisplay(in: host.bounds, to: bitmap)
                    let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                    try png.write(to: URL(fileURLWithPath: "/tmp/dictionary-recording-\(phase)-\(Int(width))-\(scheme).png"))
                    window.orderOut(nil)
                }
            }
        }
        XCTAssertEqual(actions, 0)
        XCTAssertEqual(SettingsStore.shared.customDictionaryEntries, entries)
    }

    func testReviewStatesRenderWithoutRecordingOrSaving() async throws {
        var actions = 0
        for pronunciationCount in [1, 3] {
            for width in [420.0, 760.0] {
                for scheme in [ColorScheme.light, .dark] {
                    let progress = DictionaryTrainingProgress(spellingCount: 3, pronunciationCount: pronunciationCount, pronunciationEnabled: true)
                    let view = DictionaryWordWizard(
                        word: .constant("Palermo"),
                        step: .review,
                        count: 3,
                        heard: "pal ermo",
                        variants: ["pal ermo"],
                        busy: false,
                        recording: false,
                        processing: false,
                        starting: false,
                        error: nil,
                        voiceSupported: true,
                        alreadyCorrect: false,
                        savedWord: "",
                        onContinue: { actions += 1 },
                        onRecord: { actions += 1 },
                        onSave: { actions += 1 },
                        onBack: { actions += 1 },
                        onNewWord: { actions += 1 },
                        onManual: { actions += 1 },
                        onPracticeMore: { actions += 1 },
                        pronunciationNotice: progress.pronunciationNotice,
                        pronunciationIncomplete: !progress.pronunciationReady
                    )
                    .padding(20).frame(width: width)
                    .background(scheme == .dark ? Color(white: 0.12) : Color(white: 0.96))
                    .appTheme(.adaptive(accent: FluidBrandColors.blue, colorScheme: scheme))
                    .environment(\.colorScheme, scheme)
                    let host = NSHostingView(rootView: view)
                    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 1050), styleMask: [.titled], backing: .buffered, defer: false)
                    window.contentView = host
                    window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
                    window.orderFrontRegardless()
                    try await Task.sleep(for: .milliseconds(150))
                    host.layoutSubtreeIfNeeded()
                    let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                    host.cacheDisplay(in: host.bounds, to: bitmap)
                    let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                    try png.write(to: URL(fileURLWithPath: "/tmp/dictionary-wizard-review-\(pronunciationCount)-\(Int(width))-\(scheme).png"))
                    window.orderOut(nil)
                }
            }
        }
        XCTAssertEqual(actions, 0)
    }

    func testSpellingAndPronunciationReadinessAreIndependent() {
        for spellingCount in 0...4 {
            for pronunciationCount in 0...3 {
                for enabled in [false, true] {
                    let progress = DictionaryTrainingProgress(
                        spellingCount: spellingCount, pronunciationCount: pronunciationCount, pronunciationEnabled: enabled
                    )
                    XCTAssertEqual(progress.spellingReady, spellingCount >= 3)
                    XCTAssertEqual(progress.pronunciationReady, enabled && pronunciationCount >= 3)
                    XCTAssertEqual(progress.pronunciationNotice == nil, !enabled)
                    if enabled, spellingCount >= 3, pronunciationCount < 3 {
                        XCTAssertTrue(progress.pronunciationNotice?.contains("save spelling corrections only") == true)
                    }
                }
            }
        }
    }

    func testAlreadyCorrectSpellingsCanFinishAfterAnEmptyAttempt() {
        // Empty attempts reset the consecutive streak, but do not erase successful examples.
        let progress = DictionaryTrainingProgress(spellingCount: 3, pronunciationCount: 1, pronunciationEnabled: true)
        XCTAssertTrue(progress.spellingAlreadyCorrect(variants: [], lastOutput: "palermo", target: "Palermo"))
        XCTAssertFalse(progress.pronunciationReady)
        XCTAssertFalse(progress.spellingAlreadyCorrect(variants: ["pal ermo"], lastOutput: "palermo", target: "Palermo"))
        XCTAssertFalse(progress.spellingAlreadyCorrect(variants: [], lastOutput: "", target: "Palermo"))
        XCTAssertFalse(progress.spellingAlreadyCorrect(variants: [], lastOutput: "different", target: "Palermo"))
        let incomplete = DictionaryTrainingProgress(spellingCount: 2, pronunciationCount: 0, pronunciationEnabled: false)
        XCTAssertFalse(incomplete.spellingAlreadyCorrect(variants: [], lastOutput: "palermo", target: "Palermo"))
    }

    func testIncompletePronunciationAtLimitOffersABoundedRecovery() {
        let progress = DictionaryTrainingProgress(spellingCount: 20, pronunciationCount: 2, pronunciationEnabled: true)
        XCTAssertTrue(progress.spellingReady)
        XCTAssertFalse(progress.pronunciationReady)
        XCTAssertTrue(progress.pronunciationNotice?.contains("redo recordings") == true)
    }

    func testSpeechMonitorDeadlineStopsSilenceOnceAndCancelsOldDeadline() async {
        let monitor = DictionaryTrainingEndpointMonitor()
        let stale = expectation(description: "Old deadline cannot stop new capture")
        stale.isInverted = true
        let stopped = expectation(description: "Silence reaches bounded stop")
        monitor.start(isCurrent: { true }, audioGeneration: { 0 }, readChunk: { _ in [] }, maximumDuration: .milliseconds(20)) {
            stale.fulfill()
        }
        monitor.start(isCurrent: { true }, audioGeneration: { 0 }, readChunk: { _ in [] }, maximumDuration: .milliseconds(80)) {
            stopped.fulfill()
        }
        await fulfillment(of: [stopped, stale], timeout: 0.3)
        monitor.stop()
    }

    #if arch(arm64)
    func testAutomaticSpeechEndWorksWithPronunciationOffAndAcrossToggles() async throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Resources/dictation_fixture.wav")
        let samples = try AudioConverter().resampleAudioFile(path: fixture.path) + [Float](repeating: 0, count: 32_000)
        for toggleDuringCapture in [false, true] {
            DictionaryMatcherExperiment.setEnabled(toggleDuringCapture)
            let monitor = DictionaryTrainingEndpointMonitor()
            // Measure speech-end handling after the model is ready, as the word wizard does.
            await monitor.prepare()
            let stopped = expectation(description: "Speech ends independently of pronunciation")
            var callbacks = 0
            monitor.start(
                isCurrent: { true },
                audioGeneration: { 0 },
                readChunk: { offset in
                    if toggleDuringCapture, offset > 0 {
                        DictionaryMatcherExperiment.setEnabled(false)
                    }
                    let end = offset + DictionaryTrainingEndpointDetector.chunkSize
                    return end <= samples.count ? Array(samples[offset..<end]) : []
                },
                onSpeechEnded: { callbacks += 1; stopped.fulfill() }
            )
            await fulfillment(of: [stopped], timeout: 10)
            monitor.stop()
            XCTAssertEqual(callbacks, 1)
            XCTAssertFalse(DictionaryMatcherExperiment.sharedFeaturesEnabled)
        }
    }

    func testCancelledSpeechMonitorCannotStopReplacementCapture() async throws {
        let monitor = DictionaryTrainingEndpointMonitor()
        var current = true
        let read = expectation(description: "Old capture read")
        let staleCallback = expectation(description: "No callback for stale capture")
        staleCallback.isInverted = true
        monitor.start(
            isCurrent: { current },
            audioGeneration: { 0 },
            readChunk: { _ in
                current = false
                read.fulfill()
                return [Float](repeating: 0, count: DictionaryTrainingEndpointDetector.chunkSize)
            },
            onSpeechEnded: { staleCallback.fulfill() }
        )
        await fulfillment(of: [read], timeout: 10)
        monitor.stop()
        await fulfillment(of: [staleCallback], timeout: 0.2)
    }
    #endif

    #if arch(arm64)
    func testPronunciationRoutingRequiresEligibleProfiles() async throws {
        UserDefaults.standard.removeObject(forKey: "DictionarySharedFeatureMatcherEnabled")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PronunciationDictionaryStore(fileURL: directory.appendingPathComponent("profiles.json"))
        let entry = SettingsStore.CustomDictionaryEntry(triggers: ["fluid"], replacement: "FluidVoice")
        let provider = FluidAudioProvider(
            enhancementOptions: .init(experimentalUnifiedFinalEnabled: false, pronunciationMatchingEnabled: true, customDictionaryEntries: [entry]),
            pronunciationStore: store
        )
        let empty = try await provider.refreshPronunciationRoutingForTesting(modelKey: "parakeet-v2")
        XCTAssertFalse(empty, "Default-on must preserve ordinary dictation for text-only dictionaries")

        let capture = PronunciationEnrollmentCapture(values: [1, 0], sourceFrameCount: 6, modelKey: "parakeet-v2")
        try await store.upsert(dictionaryEntryID: entry.id, label: entry.replacement, modelKey: capture.modelKey, enrollments: [capture, capture])
        provider.resetStreamingPreviewCache()
        let incomplete = try await provider.refreshPronunciationRoutingForTesting(modelKey: capture.modelKey)
        XCTAssertFalse(incomplete, "Two recordings are not an eligible pronunciation profile")

        try await store.upsert(dictionaryEntryID: entry.id, label: entry.replacement, modelKey: capture.modelKey, enrollments: [capture])
        provider.resetStreamingPreviewCache()
        let enrolled = try await provider.refreshPronunciationRoutingForTesting(modelKey: capture.modelKey)
        XCTAssertTrue(enrolled, "A trained word still enables long-dictation matching")

        UserDefaults.standard.set(false, forKey: "DictionarySharedFeatureMatcherEnabled")
        let disabled = try await provider.refreshPronunciationRoutingForTesting(modelKey: capture.modelKey)
        XCTAssertFalse(disabled, "Saved Off must override loaded profiles")
        UserDefaults.standard.removeObject(forKey: "DictionarySharedFeatureMatcherEnabled")
        let reenabled = try await provider.refreshPronunciationRoutingForTesting(modelKey: capture.modelKey)
        XCTAssertTrue(reenabled, "Re-enabling must reload profiles even before the next recording")

        provider.resetStreamingPreviewCache()
        let incompatible = try await provider.refreshPronunciationRoutingForTesting(modelKey: "unrelated-model")
        XCTAssertFalse(incompatible, "Another model's profile must not change dictation routing")

        try await store.delete(dictionaryEntryID: entry.id)
        provider.resetStreamingPreviewCache()
        let deleted = try await provider.refreshPronunciationRoutingForTesting(modelKey: capture.modelKey)
        XCTAssertFalse(deleted, "Deleting the last voice word restores ordinary dictation")
    }

    func testProfileFreeRoutingPreservesExplicitUnifiedFinalAndMeetingPolicy() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PronunciationDictionaryStore(fileURL: directory.appendingPathComponent("profiles.json"))
        for unified in [false, true] {
            let provider = FluidAudioProvider(
                enhancementOptions: .init(experimentalUnifiedFinalEnabled: unified, pronunciationMatchingEnabled: true, customDictionaryEntries: []),
                pronunciationStore: store
            )
            let incremental = try await provider.refreshPronunciationRoutingForTesting(modelKey: "parakeet-v2")
            XCTAssertEqual(incremental, unified, "The separate unified-final opt-in must keep its existing behavior")
        }
        let meeting = try FluidAudioProvider(meetingConfiguration: MeetingFinalProcessingConfiguration())
        let incremental = try await meeting.refreshPronunciationRoutingForTesting(modelKey: "parakeet-v2")
        XCTAssertFalse(incremental, "Meeting transcription must remain independent of dictation pronunciation")
    }

    func testProfileFreeLongDictationPreservesTextAndWordTimings() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let provider = FluidAudioProvider(
            modelOverride: .parakeetTDTv2,
            configureWordBoosting: false,
            enhancementOptions: .init(experimentalUnifiedFinalEnabled: false, pronunciationMatchingEnabled: true, customDictionaryEntries: []),
            pronunciationStore: PronunciationDictionaryStore(fileURL: directory.appendingPathComponent("profiles.json"))
        )
        try await provider.prepare()
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Resources/dictation_fixture.wav")
        let clip = try AudioConverter().resampleAudioFile(path: fixture.path)
        XCTAssertFalse(clip.isEmpty)
        // Give the final spoken word a real trailing capture interval. The model's
        // frame-wide ending can otherwise exceed the abruptly cut fixture, which
        // correctly makes the provider reject all timings as incomplete evidence.
        let samples = Array(repeating: clip, count: 240_000 / max(1, clip.count) + 1).flatMap { $0 }
            + [Float](repeating: 0, count: 16_000)
        XCTAssertGreaterThan(samples.count, 240_000)

        UserDefaults.standard.set(false, forKey: "DictionarySharedFeatureMatcherEnabled")
        provider.resetStreamingPreviewCache()
        let baseline = try await provider.transcribeWithWordTimings(samples)
        UserDefaults.standard.removeObject(forKey: "DictionarySharedFeatureMatcherEnabled")
        provider.resetStreamingPreviewCache()
        let preview = try await provider.transcribeStreaming(samples)
        XCTAssertFalse(preview.text.isEmpty)
        XCTAssertNil(provider.incrementalPreviewDeltaStart(totalSampleCount: samples.count + 16_000), "No unnecessary incremental session may start")
        let defaultOn = try await provider.transcribeWithWordTimings(samples)
        XCTAssertFalse(baseline.result.text.isEmpty)
        XCTAssertFalse(baseline.words.isEmpty)
        let duration = Double(samples.count) / 16_000
        XCTAssertTrue(baseline.words.allSatisfy {
            $0.start.isFinite && $0.end.isFinite && $0.start >= 0 && $0.end > $0.start && $0.end <= duration
        }, "The fixture must provide timing evidence inside its physical capture")
        XCTAssertEqual(defaultOn.result.text, baseline.result.text)
        XCTAssertEqual(defaultOn.words.map(\.text), baseline.words.map(\.text))
        XCTAssertEqual(defaultOn.words.map(\.start), baseline.words.map(\.start))
        XCTAssertEqual(defaultOn.words.map(\.end), baseline.words.map(\.end))
        let final = try await provider.transcribeFinal(samples)
        XCTAssertEqual(final.text, baseline.result.text)
        XCTAssertEqual(final.wordTimings.map(\.text), baseline.words.map(\.text), "A dictation keeps the times of its words")
    }

    func testSavedPronunciationIsPreparedBeforeFirstDictationWithoutPreview() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PronunciationDictionaryStore(fileURL: directory.appendingPathComponent("profiles.json"))
        let entry = SettingsStore.CustomDictionaryEntry(triggers: [], replacement: "TestWord")
        let provider = FluidAudioProvider(
            modelOverride: .parakeetTDTv2,
            configureWordBoosting: false,
            enhancementOptions: .init(experimentalUnifiedFinalEnabled: false, pronunciationMatchingEnabled: true, customDictionaryEntries: [entry]),
            pronunciationStore: store
        )
        provider.prepareSavedPronunciations()
        XCTAssertNil(provider.pronunciationReferencePreparationTask, "Saving must not load a model")
        try await provider.prepare()
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Resources/dictation_fixture.wav")
        let samples = try AudioConverter().resampleAudioFile(path: fixture.path)
        let training = try await provider.transcribeDictionaryTraining(samples, capturePronunciation: true)
        let capture = try XCTUnwrap(training.pronunciationEnrollment)
        func saveAndPrepare() async throws {
            try await store.upsert(
                dictionaryEntryID: entry.id,
                label: entry.replacement,
                modelKey: capture.modelKey,
                enrollments: Array(repeating: capture, count: 3),
                automaticMatchingEnabled: true
            )
            provider.prepareSavedPronunciations()
            provider.prepareSavedPronunciations()
            let preparation = try XCTUnwrap(provider.pronunciationReferencePreparationTask)
            await preparation.value
            XCTAssertTrue(provider.isReady)
            XCTAssertTrue(provider.pronunciationReferencesReady, "Voice references must be ready without a preview or final transcription")
        }

        XCTAssertFalse(provider.pronunciationReferencesReady)
        try await saveAndPrepare()
        let original = await store.allProfiles()
        let previous = try XCTUnwrap(original.first)
        XCTAssertTrue(provider.hasCachedReferences(for: previous))
        try await store.delete(dictionaryEntryID: entry.id)
        try await saveAndPrepare()
        XCTAssertFalse(provider.hasCachedReferences(for: previous), "Re-recording must free both old caches before dictation starts")
        provider.resetStreamingPreviewCache()
        let first = try await provider.transcribeFinal(samples)
        XCTAssertTrue(first.text.localizedCaseInsensitiveContains(entry.replacement), "The first short dictation must use the voice-only word")
        XCTAssertTrue(provider.pronunciationReferencesReady)
    }

    func testTrainingTranscribesSpellingsAcrossPronunciationToggle() async throws {
        let provider = FluidAudioProvider(modelOverride: .parakeetTDTv2, configureWordBoosting: false)
        try await provider.prepare()
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Resources/dictation_fixture.wav")
        let samples = try AudioConverter().resampleAudioFile(path: fixture.path)
        for enabled in [false, true, false] {
            DictionaryMatcherExperiment.setEnabled(enabled)
            let result = try await provider.transcribeDictionaryTraining(samples, capturePronunciation: enabled)
            XCTAssertFalse(result.text.isEmpty, "Spelling transcription must work with either toggle value")
            if enabled {
                XCTAssertNotNil(result.pronunciationEnrollment, "On must capture pronunciation alongside spellings")
            } else {
                XCTAssertNil(result.pronunciationEnrollment)
            }
            let entries = CustomDictionaryTrainingMerge.mergedEntries(
                current: [], replacement: "Correct spelling", triggers: [result.text], savePronunciation: false
            )
            XCTAssertEqual(entries.first?.replacement, "Correct spelling")
            XCTAssertEqual(entries.first?.triggers, try [XCTUnwrap(CustomDictionaryTrainingMerge.normalizedTrigger(result.text))])
        }
    }

    func testLegacyEdgePreparationOnlyUsesReadyCachedReferences() {
        let ids = (0..<3).map { _ in UUID() }
        let enrollments = ids.map { id in
            PronunciationEnrollmentCapture(values: [1, 0], sourceFrameCount: 2, modelKey: "parakeet-v2", inspectionID: id)
        }
        let profile = PronunciationDictionaryProfile(dictionaryEntryID: UUID(), label: "Word", modelKey: "parakeet-v2", hiddenSize: 2, enrollments: enrollments)
        XCTAssertTrue(FluidAudioProvider.preparedEdgeProfiles([profile], cache: [:]).isEmpty)
        let embedding = PronunciationEmbedding(values: [1, 0], sourceFrameCount: 2)
        let incomplete = Dictionary(uniqueKeysWithValues: ids.prefix(2).map { ($0, embedding) })
        XCTAssertTrue(FluidAudioProvider.preparedEdgeProfiles([profile], cache: incomplete).isEmpty)
        let cache = Dictionary(uniqueKeysWithValues: ids.map { ($0, embedding) })
        let ready = FluidAudioProvider.preparedEdgeProfiles([profile], cache: cache)
        XCTAssertEqual(ready.count, 1)
        XCTAssertTrue(ready[0].enrollments.allSatisfy { $0.edgeEmbedding == [1, 0] })
        XCTAssertEqual(FluidAudioProvider.preparedEdgeProfiles(ready, cache: [:]), ready, "New persisted edges need no cache or migration")
        DictionaryMatcherExperiment.setEnabled(false)
        XCTAssertTrue(FluidAudioProvider.preparedEdgeProfiles(ready, cache: cache).isEmpty)
    }

    func testTemporalCacheKeepsNinthWordAndRejectsOverflowWithoutEviction() {
        let frames = [DictionaryMatchFrames(hiddenSize: 2, values: [1, 0])]
        let entryBytes = 2 * MemoryLayout<Float>.size
        var cache = FluidAudioProvider.TemporalReferenceCache(byteLimit: 9 * entryBytes)
        for index in 0..<9 {
            XCTAssertTrue(cache.insert(frames, for: String(index)))
        }
        XCTAssertEqual(cache.byteCount, 9 * entryBytes)
        XCTAssertEqual(cache["0"], frames, "Adding a ninth word must preserve earlier references")
        XCTAssertFalse(cache.insert(frames, for: "overflow"))
        XCTAssertNil(cache["missing"], "An unprepared reference is a pure lookup miss")
        XCTAssertEqual(cache["0"], frames, "A miss or full cache must not evict existing words")
        XCTAssertTrue(cache.insert(frames, for: "0"))
        XCTAssertEqual(cache.byteCount, 9 * entryBytes, "Duplicate warming must not count memory twice")
        cache.retain(keys: ["0", "8"])
        XCTAssertEqual(cache.byteCount, 2 * entryBytes)
        XCTAssertNil(cache["1"])
        XCTAssertTrue(cache.insert(frames, for: "new"), "Deleting old profiles releases their memory")
        cache.removeAll()
        XCTAssertEqual(cache.byteCount, 0)
        XCTAssertNil(cache["0"])
    }
    #endif

    func testOriginalLearningPreservesThreeManualReferences() {
        let manual = (0..<3).map { index in
            PronunciationEnrollmentCapture(values: [Float(index)], sourceFrameCount: 1, modelKey: "parakeet-v2", inspectionID: UUID())
        }
        let original = (0..<12).map { index in
            PronunciationEnrollmentCapture(values: [Float(index)], sourceFrameCount: 1, modelKey: "parakeet-v2", originalAudioID: UUID())
        }
        let kept = PronunciationDictionaryStore.retainedEnrollments(manual + original)
        XCTAssertEqual(kept.count, 10)
        XCTAssertEqual(Array(kept.prefix(3)), manual)
        XCTAssertEqual(Array(kept.suffix(7)), Array(original.suffix(7)))
        XCTAssertEqual(PronunciationDictionaryStore.retainedEnrollments(original), Array(original.suffix(10)))
        XCTAssertEqual(PronunciationDictionaryStore.retainedEnrollments(Array(repeating: manual[0], count: 12)).count, 10)
    }

    func testRetrainingPrioritizesLatestThreeManualRecordingsAndRetainsOlderVersions() {
        let captures = (1...6).map { index in
            PronunciationEnrollmentCapture(values: [Float(index)], sourceFrameCount: 1,
                modelKey: "synthetic", inspectionID: UUID())
        }
        let kept = PronunciationDictionaryStore.retainedEnrollments(captures)
        XCTAssertEqual(PronunciationDictionaryStore.matchingEnrollments(kept), Array(captures.suffix(3)))
        XCTAssertEqual(Set(kept.compactMap(\.inspectionID)), Set(captures.compactMap(\.inspectionID)))
    }

    func testValidatedPronunciationSaveRejectsChangedExistingRecordings() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("validated-dictionary-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = PronunciationDictionaryStore(fileURL: root.appendingPathComponent("profiles.json"))
        let entryID = UUID()
        let capture = PronunciationEnrollmentCapture(values: [1, 0], sourceFrameCount: 1, modelKey: "synthetic")
        try await store.upsert(dictionaryEntryID: entryID, label: "Слово", modelKey: "synthetic", enrollments: [capture])
        do {
            try await store.upsert(dictionaryEntryID: entryID, label: "Слово", modelKey: "synthetic",
                enrollments: [capture], expectedExistingEnrollments: [])
            XCTFail("An intervening enrollment must invalidate the prior readiness check")
        } catch let error as PronunciationDictionaryStoreError {
            XCTAssertEqual(error, .staleEvidence)
        }
        let profiles = await store.profiles(modelKey: "synthetic")
        XCTAssertEqual(profiles.first?.enrollments.count, 1)
    }

    func testOriginalReferenceReadsOnlyFocalPCMAndChecksEntry() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PronunciationDictionaryStore(fileURL: directory.appendingPathComponent("profiles.json"))
        let entryID = UUID()
        let evidence = DictionaryLearningAudioEvidence(
            recordingID: UUID(),
            modelKey: "parakeet-v2",
            observedText: "word",
            sourceWordRange: 0..<1,
            sourceSampleRange: 0..<4,
            focalSampleRange: 1..<3,
            samples: [0.1, 0.2, 0.3, 0.4]
        )
        let capture = PronunciationEnrollmentCapture(values: [1, 0], sourceFrameCount: 1, modelKey: evidence.modelKey)
        let revision = await store.revision(for: entryID)
        _ = try await store.learnOriginalAudio(entryID: entryID, label: "Word", evidenceID: UUID(), evidence: evidence, capture: capture, expectedRevision: revision)
        let profiles = await store.allProfiles()
        let saved = try XCTUnwrap(profiles.first?.enrollments.first)
        let samples = try await store.originalAudioSamples(for: saved, entryID: entryID)
        XCTAssertEqual(samples, [0.2, 0.3])
        do {
            _ = try await store.originalAudioSamples(for: saved, entryID: UUID())
            XCTFail("A different entry must not reuse another word's recording")
        } catch {}
    }

    func testVoiceTrainingKeepsPronunciationWithoutBasicTextAliases() async {
        let filtered = await VoiceTrainingAliasFilter.filter(["a", "the", "and"])
        let entries = CustomDictionaryTrainingMerge.mergedEntries(
            current: [], replacement: "Lyft", triggers: filtered.accepted, savePronunciation: true
        )
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries.first?.replacement, "Lyft")
        XCTAssertEqual(entries.first?.triggers, ["lyft"], "Only the canonical spelling anchors the voice profile")
    }

    func testVoiceTrainingFilterPreservesExistingManualRules() async {
        let manual = SettingsStore.CustomDictionaryEntry(triggers: ["now"], replacement: "Lyft")
        let unrelated = SettingsStore.CustomDictionaryEntry(triggers: ["but"], replacement: "ManualChoice")
        let filtered = await VoiceTrainingAliasFilter.filter(["an", "the"])
        let entries = CustomDictionaryTrainingMerge.mergedEntries(
            current: [manual, unrelated], replacement: "Lyft", triggers: filtered.accepted, savePronunciation: true
        )
        XCTAssertEqual(entries, [manual, unrelated])
        XCTAssertEqual(CustomDictionaryManualEntry.normalizedTriggers(["but", "now", "right now"]), ["but", "now", "right now"])
    }

    func testBasicWordsCannotCreateTextOnlyTrainingRules() async {
        let filtered = await VoiceTrainingAliasFilter.filter(["the"])
        let entries = CustomDictionaryTrainingMerge.mergedEntries(
            current: [], replacement: "Lyft", triggers: filtered.accepted
        )
        XCTAssertTrue(entries.isEmpty)
    }

    func testVoiceTrainingCanSaveCorrectlySpelledWordsAndPhrasesWithoutPronunciation() async {
        let filtered = await VoiceTrainingAliasFilter.filter(["hello", "right now", "fluid voice"])
        let entries = CustomDictionaryTrainingMerge.mergedEntries(
            current: [], replacement: "FluidVoice", triggers: filtered.accepted
        )
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(Set(entries.first?.triggers ?? []), Set(["hello", "right now", "fluid voice"]))
    }

    func testOptionsHoldTheCountdownAndLeadBackToTheChoice() {
        let session = AutomaticDictionaryTrainingSession(
            candidate: .init(heardText: "super base", correctedText: "Supabase"),
            asr: AppServices.shared.asr
        )
        var interactions = 0
        session.onInteraction = { interactions += 1 }

        session.showOptions()
        XCTAssertEqual(session.screen, .options)
        XCTAssertEqual(interactions, 1)

        session.returnToChoice()
        XCTAssertEqual(session.screen, .choice)
    }

    func testRepeatedCorrectionKeepsTheReviewOpenWithoutReportingSuccess() {
        let entry = SettingsStore.CustomDictionaryEntry(triggers: ["super base"], replacement: "Supabase")
        let unrelated = SettingsStore.CustomDictionaryEntry(triggers: ["other"], replacement: "Other")
        self.withRestoredDictionary([entry, unrelated]) {
            let session = AutomaticDictionaryTrainingSession(
                candidate: .init(heardText: "Super base", correctedText: "Supabase"),
                asr: AppServices.shared.asr
            )
            var successes = 0
            session.onSuccess = { successes += 1 }

            session.addOnlyCorrection()

            XCTAssertEqual(SettingsStore.shared.customDictionaryEntries, [entry, unrelated])
            XCTAssertEqual(session.screen, .choice)
            XCTAssertEqual(successes, 0)
            XCTAssertTrue(session.hasError)
            XCTAssertTrue(session.statusMessage.contains("No new spelling corrections were saved"))
        }
    }

    func testANewCorrectionStillSavesAndReportsSuccess() {
        let unrelated = SettingsStore.CustomDictionaryEntry(triggers: ["other"], replacement: "Other")
        self.withRestoredDictionary([unrelated]) {
            let session = AutomaticDictionaryTrainingSession(
                candidate: .init(heardText: "Super base", correctedText: "Supabase"),
                asr: AppServices.shared.asr
            )
            var successes = 0
            session.onSuccess = { successes += 1 }

            session.addOnlyCorrection()

            let entries = SettingsStore.shared.customDictionaryEntries
            XCTAssertTrue(entries.contains(unrelated))
            XCTAssertEqual(entries.first(where: { $0.replacement == "Supabase" })?.triggers, ["super base"])
            XCTAssertEqual(session.screen, .success)
            XCTAssertEqual(successes, 1)
            XCTAssertFalse(session.hasError)
        }
    }

    private func correctionArchiveCandidate() throws -> AutomaticDictionaryCorrectionCandidate {
        let oldConsent = SettingsStore.shared.dictionaryCorrectionArchiveEnabled
        SettingsStore.shared.dictionaryCorrectionArchiveEnabled = true
        defer { SettingsStore.shared.dictionaryCorrectionArchiveEnabled = oldConsent }
        let admission = try XCTUnwrap(DictionaryCorrectionArchiveAdmission.capture(filePersistenceAllowed: true))
        let recording = try XCTUnwrap(DictionaryCorrectionRecording(model: "fixture", rawTranscript: "Nora", samples: [0.1], archiveAdmission: admission))
        var candidate = AutomaticDictionaryCorrectionCandidate(heardText: "Nora", correctedText: "Norah")
        candidate.trainingExample = DictionaryCorrectionExample.make(
            id: candidate.id,
            recording: recording,
            before: "Nora",
            after: "Norah",
            insertedRange: NSRange(location: 0, length: 4),
            heardWord: "Nora",
            correctedWord: "Norah"
        )
        return candidate
    }

    func testArchiveFailureKeepsDictionaryCorrectionAndExplainsMissingAudio() async throws {
        for error in [DictionaryCorrectionArchive.ArchiveError.capacityReached as Error, CocoaError(.fileWriteOutOfSpace)] {
            let finished = expectation(description: "Archive failure is shown")
            let session = try AutomaticDictionaryTrainingSession(
                candidate: self.correctionArchiveCandidate(),
                asr: AppServices.shared.asr,
                archiveExample: { _ in throw error }
            )
            session.onSuccess = { finished.fulfill() }
            self.withRestoredDictionary([]) {
                session.addOnlyCorrection()
                XCTAssertEqual(SettingsStore.shared.customDictionaryEntries.first?.replacement, "Norah")
                XCTAssertEqual(session.capturePhase, .processing)
                XCTAssertEqual(session.screen, .choice)
            }
            await fulfillment(of: [finished], timeout: 2)
            XCTAssertEqual(session.screen, .success)
            XCTAssertEqual(session.capturePhase, .idle)
            XCTAssertNotNil(session.archiveWarning)
            XCTAssertFalse(session.hasError, "The dictionary correction itself succeeded")
            if case DictionaryCorrectionArchive.ArchiveError.capacityReached = error {
                XCTAssertTrue(session.archiveWarning?.contains("archive is full") == true)
            }
        }
    }

    func testArchiveSuccessCompletesWithoutAWarning() async throws {
        let finished = expectation(description: "Archive succeeded")
        let session = try AutomaticDictionaryTrainingSession(
            candidate: self.correctionArchiveCandidate(),
            asr: AppServices.shared.asr,
            archiveExample: { _ in }
        )
        session.onSuccess = { finished.fulfill() }
        self.withRestoredDictionary([]) {
            session.addOnlyCorrection()
            let savedEntries = SettingsStore.shared.customDictionaryEntries
            session.beginTraining()
            session.addOnlyCorrection()
            XCTAssertEqual(session.screen, .choice, "Training cannot interrupt an accepted audio save")
            XCTAssertEqual(session.capturePhase, .processing)
            XCTAssertEqual(session.statusMessage, AppLocalization.text("Saving audio locally..."))
            XCTAssertEqual(SettingsStore.shared.customDictionaryEntries, savedEntries)
        }
        await fulfillment(of: [finished], timeout: 2)
        XCTAssertEqual(session.screen, .success)
        XCTAssertEqual(session.capturePhase, .idle)
        XCTAssertNil(session.archiveWarning)
    }

    func testClosingAcceptedCorrectionDoesNotCancelArchiveOrReopenPrompt() async throws {
        let archived = expectation(description: "Accepted audio still saved")
        let noPrompt = expectation(description: "Closed prompt stays closed")
        noPrompt.isInverted = true
        let session = try AutomaticDictionaryTrainingSession(
            candidate: self.correctionArchiveCandidate(),
            asr: AppServices.shared.asr,
            archiveExample: { _ in archived.fulfill() }
        )
        session.onSuccess = { noPrompt.fulfill() }
        self.withRestoredDictionary([]) {
            session.addOnlyCorrection()
            session.cancel()
        }
        await fulfillment(of: [archived, noPrompt], timeout: 2)
        XCTAssertNotEqual(session.screen, .success)
    }

    func testKeepsWhitespaceOnlyReplacements() {
        XCTAssertEqual(CustomDictionaryManualEntry.sanitizedReplacement("\n"), "\n")
        XCTAssertEqual(CustomDictionaryManualEntry.sanitizedReplacement(" "), " ")
        XCTAssertEqual(CustomDictionaryManualEntry.sanitizedReplacement("\t"), "\t")
        XCTAssertEqual(CustomDictionaryManualEntry.sanitizedReplacement(""), "")
        XCTAssertEqual(CustomDictionaryManualEntry.sanitizedReplacement("  FluidVoice \n"), "FluidVoice")
    }

    func testRendersWhitespaceReplacementsVisibly() {
        XCTAssertEqual(CustomDictionaryManualEntry.replacementDisplayText("\n"), "⏎")
        XCTAssertEqual(CustomDictionaryManualEntry.replacementDisplayText(" "), "␣")
        XCTAssertEqual(CustomDictionaryManualEntry.replacementDisplayText("\t"), "⇥")
        XCTAssertEqual(CustomDictionaryManualEntry.replacementDisplayText(" \n"), "␣⏎")
        XCTAssertEqual(CustomDictionaryManualEntry.replacementDisplayText("FluidVoice"), "FluidVoice")
        XCTAssertEqual(CustomDictionaryManualEntry.replacementDisplayText(""), "")
    }

    func testInstantReplacementDoesNotEnterParakeetBoostVocabulary() {
        let replacement = SettingsStore.CustomDictionaryEntry(
            triggers: ["sean"],
            replacement: "Shaun"
        )
        let explicitBoost = ParakeetVocabularyStore.VocabularyConfig.Term(
            text: "FluidVoice",
            weight: 10,
            aliases: ["fluid voice"]
        )

        self.withRestoredDictionary([replacement]) {
            let terms = ParakeetVocabularyStore.normalizedBoostTerms([explicitBoost])

            XCTAssertEqual(terms.map(\.text), ["FluidVoice"])
            XCTAssertEqual(terms.first?.aliases, ["fluid voice"])
            XCTAssertFalse(terms.contains { $0.text.caseInsensitiveCompare("Shaun") == .orderedSame })
            XCTAssertFalse(terms.contains { $0.aliases.contains("sean") })
        }
    }

    func testInstantReplacementStillRequiresExactWholeWordTrigger() {
        let replacement = SettingsStore.CustomDictionaryEntry(
            triggers: ["sean"],
            replacement: "Shaun"
        )

        self.withRestoredDictionary([replacement]) {
            XCTAssertEqual(ASRService.applyCustomDictionary("Did you mean Monday?"), "Did you mean Monday?")
            XCTAssertEqual(ASRService.applyCustomDictionary("Ask sean Monday."), "Ask Shaun Monday.")
        }
    }

    func testWhitespaceReplacementSurvivesTransferAndReplacement() throws {
        let document = DictionaryTransferDocument(
            replacements: [DictionaryTransferReplacement(from: ["new line"], to: "\n")],
            customWords: []
        )

        let data = try DictionaryTransferService.shared.encode(document)
        let decoded = try DictionaryTransferService.shared.decode(data)
        let state = try DictionaryTransferService.importState(
            document: decoded,
            mode: .replace,
            currentReplacements: [],
            currentCustomWords: []
        )

        XCTAssertEqual(state.replacements.first?.replacement, "\n")
        self.withRestoredDictionary(state.replacements) {
            XCTAssertEqual(ASRService.applyCustomDictionary("first new line second"), "first\nsecond")
        }
    }

    func testWhitespaceReplacementsOwnAdjacentHorizontalSeparators() {
        let entries = [
            SettingsStore.CustomDictionaryEntry(triggers: ["new line"], replacement: "\n"),
            SettingsStore.CustomDictionaryEntry(triggers: ["new paragraph"], replacement: "\n\n"),
            SettingsStore.CustomDictionaryEntry(triggers: ["tab over"], replacement: "\t"),
            SettingsStore.CustomDictionaryEntry(triggers: ["little space"], replacement: " "),
        ]

        self.withRestoredDictionary(entries) {
            XCTAssertEqual(ASRService.applyCustomDictionary("first new line second"), "first\nsecond")
            XCTAssertEqual(ASRService.applyCustomDictionary("first  new paragraph  second"), "first\n\nsecond")
            XCTAssertEqual(ASRService.applyCustomDictionary("first tab over second"), "first\tsecond")
            XCTAssertEqual(ASRService.applyCustomDictionary("first   little space   second"), "first second")
            XCTAssertEqual(ASRService.applyCustomDictionary("first\n  new line  second"), "first\n\nsecond")
        }
    }

    func testTransferStillRejectsEmptyAndTrimsVisibleReplacement() throws {
        let document = DictionaryTransferDocument(
            replacements: [
                DictionaryTransferReplacement(from: ["empty"], to: ""),
                DictionaryTransferReplacement(from: ["fluid voice"], to: " FluidVoice \n"),
            ],
            customWords: []
        )

        let decoded = try DictionaryTransferService.shared.decode(DictionaryTransferService.shared.encode(document))

        XCTAssertEqual(decoded.replacements.count, 1)
        XCTAssertEqual(decoded.replacements.first?.to, "FluidVoice")
    }

    func testLocalAPIAcceptsWhitespaceReplacementAndRejectsEmpty() async throws {
        let body = Data(#"{"mode":"replace","entries":[{"triggers":["new line"],"replacement":"\n"},{"triggers":["empty"],"replacement":""}]}"#.utf8)
        let request = LocalAPI.Request(
            method: "POST",
            path: "/v1/dictionary/replacements",
            query: [:],
            headers: ["content-type": "application/json"],
            body: body
        )

        try await self.withRestoredDictionaryAsync {
            let response = await DictionaryAPIController().handle(request)

            XCTAssertEqual(response.status, 200)
            XCTAssertEqual(SettingsStore.shared.customDictionaryEntries.count, 1)
            XCTAssertEqual(SettingsStore.shared.customDictionaryEntries.first?.triggers, ["new line"])
            XCTAssertEqual(SettingsStore.shared.customDictionaryEntries.first?.replacement, "\n")
        }
    }

    func testCaseSensitiveTimesPreserveOrdinaryAmAndWholeWordBoundaries() {
        let entries: [SettingsStore.CustomDictionaryEntry] = [
            .init(triggers: ["AM", "a.m."], replacement: "am", caseSensitive: true),
            .init(triggers: ["PM", "p.m."], replacement: "pm", caseSensitive: true),
        ]
        self.withRestoredDictionary(entries) {
            XCTAssertEqual(
                ASRService.applyCustomDictionary("I am ready at 9 AM or 10 a.m., then 2 PM or 3 p.m."),
                "I am ready at 9 am or 10 am, then 2 pm or 3 pm"
            )
            XCTAssertEqual(
                ASRService.applyCustomDictionary("I am AMPLE; Am and Pm stay unchanged."),
                "I am AMPLE; Am and Pm stay unchanged."
            )
            XCTAssertEqual(SettingsStore.shared.customDictionaryEntries, entries)
        }
    }

    func testLegacyRulesRemainCaseInsensitiveAndKeepLiteralReplacementCase() throws {
        let id = UUID()
        let legacy = Data("{\"id\":\"\(id)\",\"triggers\":[\"FLUID VOICE\"],\"replacement\":\"FluidVoice\"}".utf8)
        let entry = try JSONDecoder().decode(SettingsStore.CustomDictionaryEntry.self, from: legacy)
        XCTAssertFalse(entry.caseSensitive)
        XCTAssertEqual(entry.triggers, ["FLUID VOICE"])
        self.withRestoredDictionary([entry]) {
            XCTAssertEqual(ASRService.applyCustomDictionary("fluid voice, Fluid Voice, FLUID VOICE"), "FluidVoice, FluidVoice, FluidVoice")
        }
        let decoded = try JSONDecoder().decode(SettingsStore.CustomDictionaryEntry.self, from: JSONEncoder().encode(entry))
        XCTAssertEqual(decoded, entry)
    }

    func testCaseSensitiveEntriesRoundTripAndVariantsDoNotCollapse() throws {
        let entry = SettingsStore.CustomDictionaryEntry(triggers: [" AM ", "am"], replacement: "a.m.", caseSensitive: true)
        XCTAssertEqual(entry.triggers, ["AM", "am"])
        XCTAssertEqual(try JSONDecoder().decode(SettingsStore.CustomDictionaryEntry.self, from: JSONEncoder().encode(entry)), entry)
        XCTAssertEqual(CustomDictionaryManualEntry.normalizedDraftTriggers("AM, am, AM", caseSensitive: true), ["AM", "am"])
        XCTAssertEqual(CustomDictionaryManualEntry.normalizedDraftTriggers("AM, am, AM"), ["AM"])
        let exact = DictionaryTriggerIndex(entries: [.init(triggers: ["AM"], replacement: "am", caseSensitive: true)])
        XCTAssertEqual(exact.duplicates(["am"], caseSensitive: true), [])
        XCTAssertEqual(exact.duplicates(["AM"], caseSensitive: true), ["AM"])
        XCTAssertEqual(exact.duplicates(["am"], caseSensitive: false), ["am"])
        let broad = DictionaryTriggerIndex(entries: [.init(triggers: ["am"], replacement: "a.m.")])
        XCTAssertEqual(broad.duplicates(["AM"], caseSensitive: true), ["AM"])
    }

    func testFinalCaseRulesSurviveCleanupWithoutReplayingOrdinaryRules() {
        let entries: [SettingsStore.CustomDictionaryEntry] = [
            .init(triggers: ["AM", "a.m."], replacement: "am", caseSensitive: true),
            .init(triggers: ["PM", "p.m."], replacement: "pm", caseSensitive: true),
            .init(triggers: ["alias"], replacement: "Name"),
            .init(triggers: ["title"], replacement: "Title With Extra Words", caseSensitive: true),
        ]
        self.withRestoredDictionary(entries) {
            let cleaned = "I am free at 9 a.m. or 2 PM, alias and title."
            let final = ASRService.applyCaseSensitiveDictionary(cleaned)
            XCTAssertEqual(final, "I am free at 9 am or 2 pm, alias and title.")
            XCTAssertEqual(ASRService.applyCaseSensitiveDictionary(final), final)
            let frozen = ASRService.caseSensitiveDictionaryRules()
            var updated = entries
            updated[0].caseSensitive = false
            SettingsStore.shared.customDictionaryEntries = updated
            ASRService.invalidateDictionaryCache()
            XCTAssertEqual(ASRService.applyCaseSensitiveDictionary("9 AM and 2 PM"), "9 AM and 2 pm")
            XCTAssertEqual(ASRService.applyCaseSensitiveDictionary("9 AM and 2 PM", rules: frozen), "9 am and 2 pm")
        }
    }

    func testCaseVariantsRemainSeparateThroughTransferAndMerge() throws {
        let document = DictionaryTransferDocument(replacements: [
            .init(from: ["US"], to: "United States", caseSensitive: true),
            .init(from: ["us"], to: "ourselves", caseSensitive: true),
        ], customWords: [])
        let decoded = try DictionaryTransferService.shared.decode(DictionaryTransferService.shared.encode(document))
        XCTAssertEqual(decoded, document)
        let untouched = SettingsStore.CustomDictionaryEntry(triggers: ["other"], replacement: "Other")
        let state = try DictionaryTransferService.importState(document: decoded, mode: .merge, currentReplacements: [untouched], currentCustomWords: [])
        XCTAssertEqual(state.replacements.count, 3)
        XCTAssertEqual(state.replacements.first, untouched)
        self.withRestoredDictionary(state.replacements) {
            XCTAssertEqual(ASRService.applyCustomDictionary("US, us, Us"), "United States, ourselves, Us")
        }
    }

    func testReplacingAndDeletingSpellingsKeepsDictationReady() async throws {
        try await self.withRestoredDictionaryAsync {
            let settings = SettingsStore.shared
            let originalModel = settings.selectedSpeechModel
            defer { settings.selectedSpeechModel = originalModel }
            settings.selectedSpeechModel = .parakeetTDTv2
            settings.customDictionaryEntries = []
            let asr = ASRService()
            asr.isAsrReady = true
            let trigger = "fvtestspelling"
            XCTAssertEqual(ASRService.applyCustomDictionary(trigger), trigger)
            var changes: [Notification.Name] = []
            let center = NotificationCenter.default
            let subscription = center.publisher(for: .dictionaryReplacementsDidChange)
                .merge(with: center.publisher(for: .parakeetVocabularyDidChange))
                .sink { changes.append($0.name) }
            defer { subscription.cancel() }

            settings.customDictionaryEntries = [.init(triggers: [trigger], replacement: "First")]
            XCTAssertEqual(ASRService.applyCustomDictionary(trigger), "First")
            let controller = DictionaryAPIController()
            let payload = try JSONSerialization.data(withJSONObject: ["mode": "replace", "entries": [["triggers": [trigger], "replacement": "Second"]]])
            let response = await controller.handle(.init(method: "POST", path: "/v1/dictionary/replacements", query: [:], headers: [:], body: payload))
            XCTAssertEqual(response.status, 200)
            XCTAssertEqual(ASRService.applyCustomDictionary(trigger), "Second")
            settings.customDictionaryEntries = []
            XCTAssertEqual(ASRService.applyCustomDictionary(trigger), trigger)
            let invalid = await controller.handle(.init(method: "POST", path: "/v1/dictionary/replacements", query: [:], headers: [:], body: Data("{".utf8)))
            XCTAssertEqual(invalid.status, 400)
            XCTAssertEqual(changes, Array(repeating: .dictionaryReplacementsDidChange, count: 3))
            try await Task { @MainActor in
                let lease = try asr.acquireExclusiveActivity(.dictation)
                asr.releaseExclusiveActivity(lease)
            }.value
            XCTAssertTrue(asr.isAsrReady)
        }
    }

    func testLocalAPIPreservesCaseAndMatchingModeWithoutReplacingOtherVariants() async throws {
        try await self.withRestoredDictionaryAsync {
            SettingsStore.shared.customDictionaryEntries = []
            let controller = DictionaryAPIController()
            for (trigger, replacement) in [("AM", "am"), ("am", "AM")] {
                let payload = try JSONSerialization.data(withJSONObject: ["triggers": [trigger], "replacement": replacement, "caseSensitive": true])
                let response = await controller.handle(.init(method: "POST", path: "/v1/dictionary/replacements", query: [:], headers: [:], body: payload))
                XCTAssertEqual(response.status, 200)
            }
            let entries = SettingsStore.shared.customDictionaryEntries
            XCTAssertEqual(entries.count, 2)
            XCTAssertTrue(entries.allSatisfy(\.caseSensitive))
            XCTAssertEqual(Set(entries.flatMap(\.triggers)), ["AM", "am"])
            let response = await controller.handle(.init(method: "GET", path: "/v1/dictionary/replacements", query: [:], headers: [:], body: Data()))
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: response.body) as? [String: Any])
            let items = try XCTUnwrap(object["items"] as? [[String: Any]])
            XCTAssertTrue(items.allSatisfy { $0["caseSensitive"] as? Bool == true })
            let imported = try DictionaryTransferService.shared.decode(response.body)
            XCTAssertTrue(imported.replacements.allSatisfy(\.caseSensitive))
        }
    }

    func testMatchedInitialCasePreferenceSurvivesSmartCapsWithoutChangingUnmatchedAm() {
        let caps = SettingsStore.shared.contextAwareCapitalizationEnabled
        let spacing = SettingsStore.shared.continuousDictationSpacingEnabled
        defer {
            SettingsStore.shared.contextAwareCapitalizationEnabled = caps
            SettingsStore.shared.continuousDictationSpacingEnabled = spacing
        }
        SettingsStore.shared.contextAwareCapitalizationEnabled = true
        SettingsStore.shared.continuousDictationSpacingEnabled = false
        self.withRestoredDictionary([.init(triggers: ["AM", "a.m."], replacement: "am", caseSensitive: true)]) {
            let rules = ASRService.caseSensitiveDictionaryRules()
            for input in ["AM works", "a.m. works", "9 AM works"] {
                var initial: DictionaryReplacementRule?
                let corrected = ASRService.applyCustomDictionary(input, onInitialReplacement: { initial = $0 })
                XCTAssertNotNil(initial)
                for preceding in ["", "Already writing"] {
                    let capitalized = ASRService.applyContinuousDictationFormatting(corrected, precedingText: preceding)
                    XCTAssertEqual(ASRService.applyCaseSensitiveDictionary(capitalized, rules: rules, initialRule: initial), corrected)
                }
                XCTAssertEqual(ASRService.applyCaseSensitiveDictionary("Am works", rules: rules, initialRule: initial), "am works")
                XCTAssertEqual(ASRService.applyCaseSensitiveDictionary("I am ready", rules: rules, initialRule: initial), "I am ready")
            }
            for input in ["Am I ready?", "I am ready", "AMAZING work"] {
                var initial: DictionaryReplacementRule?
                let corrected = ASRService.applyCustomDictionary(input, onInitialReplacement: { initial = $0 })
                XCTAssertNil(initial)
                let capitalized = ASRService.applyContinuousDictationFormatting(corrected, precedingText: "")
                XCTAssertEqual(ASRService.applyCaseSensitiveDictionary(capitalized, rules: rules, initialRule: initial), input)
            }
        }
    }

    func testAnExplicitUnchangedInitialSpellingIsProtectedAndSurvivesRuleEdits() {
        self.withRestoredDictionary([.init(triggers: ["AM"], replacement: "AM", caseSensitive: true)]) {
            var initial: DictionaryReplacementRule?
            XCTAssertEqual(ASRService.applyCustomDictionary("AM works", onInitialReplacement: { initial = $0 }), "AM works")
            XCTAssertNotNil(initial)
            SettingsStore.shared.customDictionaryEntries = []
            ASRService.invalidateDictionaryCache()
            XCTAssertEqual(ASRService.applyCaseSensitiveDictionary("aM works", rules: [], initialRule: initial), "AM works")
            XCTAssertEqual(ASRService.applyCaseSensitiveDictionary("An entirely different rewrite", rules: [], initialRule: initial), "An entirely different rewrite")
        }
    }

    func testNewManualDraftsResetAbandonedMatchingChoices() {
        let abandoned = DictionaryManualDraft(triggers: "AM", replacement: "am", caseSensitive: true)
        let fresh = DictionaryManualDraft()
        let seeded = DictionaryManualDraft(triggers: "alias", replacement: "Name")
        XCTAssertTrue(abandoned.caseSensitive)
        XCTAssertFalse(fresh.caseSensitive)
        XCTAssertTrue(fresh.triggers.isEmpty)
        XCTAssertTrue(fresh.replacement.isEmpty)
        XCTAssertFalse(seeded.caseSensitive)
        XCTAssertEqual(seeded.triggers, "alias")
    }

    func testManualTrainingDuplicateIndexRejectsOwnedSpellingsWithoutDroppingCaseVariants() {
        var entries: [SettingsStore.CustomDictionaryEntry] = [
            .init(triggers: ["alias"], replacement: "Existing Name"),
            .init(triggers: ["US"], replacement: "United States", caseSensitive: true),
        ]
        let snapshot = DictionaryTriggerIndex(entries: entries)
        XCTAssertEqual(snapshot.duplicates(["alias", "ALIAS", "us"], caseSensitive: false), ["alias", "ALIAS", "us"])
        XCTAssertEqual(snapshot.duplicates(["us"], caseSensitive: true), [])
        XCTAssertEqual(DictionaryTriggerIndex(entries: entries, excluding: entries[0].id).duplicates(["alias"], caseSensitive: false), [])
        entries[0].triggers = ["changed"]
        XCTAssertEqual(snapshot.duplicates(["alias"], caseSensitive: false), ["alias"], "Published validation snapshots must not change underneath a draft")
    }

    func testUnicodeDuplicateChecksRespectBroadAndExactMatching() {
        for (saved, variant) in [("ς", "σ"), ("ß", "ss"), ("É", "e\u{301}")] {
            let exact = DictionaryTriggerIndex(entries: [.init(triggers: [saved], replacement: "Saved", caseSensitive: true)])
            XCTAssertEqual(exact.duplicates([variant], caseSensitive: false), [variant])
            XCTAssertEqual(exact.duplicates([variant], caseSensitive: true), [])
            let broad = DictionaryTriggerIndex(entries: [.init(triggers: [saved], replacement: "Saved")])
            XCTAssertEqual(broad.duplicates([variant], caseSensitive: true), [variant])
            XCTAssertTrue(SettingsStore.CustomDictionaryEntry.triggersOverlap(saved, caseSensitive: true, variant, caseSensitive: false))
            XCTAssertEqual(CustomDictionaryManualEntry.normalizedTriggers([saved, variant]), [saved])
            XCTAssertEqual(CustomDictionaryManualEntry.normalizedTriggers([saved, variant], caseSensitive: true), [saved, variant])
        }
    }

    func testExactCaseOverrideDoesNotDisableBuiltInCorrectionsForOtherCases() {
        self.withRestoredDictionary([.init(triggers: ["POST HOC"], replacement: "Custom Choice", caseSensitive: true)]) {
            XCTAssertEqual(ASRService.applyCustomDictionary("POST HOC, post hoc, Post Hoc"), "Custom Choice, PostHog, PostHog")
        }
        // Pichi: the built-in product correction comes from AppBrand, so the product spelling does too.
        self.withRestoredDictionary([.init(triggers: ["CUSTOM"], replacement: AppBrand.appName.uppercased(), caseSensitive: true)]) {
            XCTAssertEqual(ASRService.applyCustomDictionary("CUSTOM, \(AppBrand.appName.lowercased())"), "\(AppBrand.appName.uppercased()), \(AppBrand.appName)")
        }
    }

    func testAutomaticTrainingCannotBroadenAnExactCaseRule() {
        let exact = SettingsStore.CustomDictionaryEntry(triggers: ["AM"], replacement: "am", caseSensitive: true)
        let trained = CustomDictionaryTrainingMerge.mergedEntries(current: [exact], replacement: "a.m.", triggers: ["am"])
        XCTAssertEqual(trained, [exact])
        for spelling in ["am", "AM"] {
            let pronunciation = CustomDictionaryTrainingMerge.mergedEntries(
                current: [exact], replacement: spelling, triggers: [], savePronunciation: true
            )
            XCTAssertEqual(pronunciation, [exact], "A pronunciation anchor must not broaden an exact rule")
        }
    }

    private func withRestoredDictionary(_ entries: [SettingsStore.CustomDictionaryEntry], run: () -> Void) {
        let original = SettingsStore.shared.customDictionaryEntries
        defer {
            SettingsStore.shared.customDictionaryEntries = original
            ASRService.invalidateDictionaryCache()
        }
        SettingsStore.shared.customDictionaryEntries = entries
        ASRService.invalidateDictionaryCache()
        run()
    }

    private func withRestoredDictionaryAsync(run: () async throws -> Void) async throws {
        let original = SettingsStore.shared.customDictionaryEntries
        defer {
            SettingsStore.shared.customDictionaryEntries = original
            ASRService.invalidateDictionaryCache()
        }
        try await run()
    }
}

extension CustomDictionaryManualEntryTests {
    func testMatchLevelPersistsOnlyForSelectedWordAndSurvivesMoreTraining() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("profiles.json")
        let store = PronunciationDictionaryStore(fileURL: url)
        let targetID = UUID(), otherID = UUID()
        let capture = PronunciationEnrollmentCapture(values: [1, 0], sourceFrameCount: 4, modelKey: "parakeet-v2")
        try await store.upsert(dictionaryEntryID: targetID, label: "Target", modelKey: capture.modelKey, enrollments: [capture, capture, capture])
        try await store.upsert(dictionaryEntryID: otherID, label: "Other", modelKey: capture.modelKey, enrollments: [capture, capture, capture])
        let original = await store.allProfiles()
        try await store.setMatchThreshold(0.45, dictionaryEntryID: targetID)
        let reloaded = await PronunciationDictionaryStore(fileURL: url).allProfiles()
        XCTAssertEqual(reloaded.first { $0.dictionaryEntryID == targetID }?.matchThreshold, 0.45)
        XCTAssertEqual(reloaded.first { $0.dictionaryEntryID == otherID }, original.first { $0.dictionaryEntryID == otherID })
        XCTAssertEqual(reloaded.first?.enrollments, original.first?.enrollments)
        try await store.upsert(dictionaryEntryID: targetID, label: "Target", modelKey: capture.modelKey, enrollments: [capture])
        let updated = await store.allProfiles()
        XCTAssertEqual(updated.first { $0.dictionaryEntryID == targetID }?.matchThreshold, 0.45)
        do {
            try await store.setMatchThreshold(.nan, dictionaryEntryID: targetID)
            XCTFail("Invalid levels must not be persisted")
        } catch {}
        do {
            try await store.setMatchThreshold(0.45, dictionaryEntryID: UUID())
            XCTFail("A deleted word must not be recreated by a pending save")
        } catch {}
        let afterInvalid = await store.allProfiles()
        XCTAssertEqual(afterInvalid, updated)
    }
}

extension CustomDictionaryManualEntryTests {
    private func inspectionFixture() -> DictionaryAudioInspection {
        DictionaryAudioInspection(
            samples: Array(repeating: 0, count: 320) + Array(repeating: 0.2, count: 1280) + Array(repeating: 0, count: 960),
            recordedSampleCount: 2400,
            frames: [.init(offset: 0, frameDuration: 0.08, hiddenSize: 2, values: [1, 0, 0, 1])],
            words: [.init(text: "word", start: 0, end: 0.16)],
            selectedStart: 0,
            selectedEnd: 0.16
        )
    }

    func testAudioInspectionCutsAreBoundedAndDoNotMutateEvidence() async throws {
        let audio = self.inspectionFixture()
        XCTAssertTrue(audio.isValid)
        XCTAssertEqual(audio.embedding(start: 0, end: 0.08), [1, 0])
        XCTAssertEqual(audio.embedding(start: 0.08, end: 0.16), [0, 1])
        XCTAssertNil(audio.embedding(start: .nan, end: 0.16))
        XCTAssertNil(audio.embedding(start: 0, end: 1))
        XCTAssertNil(audio.embedding(start: 0.08, end: 0.08))
        let original = audio
        let score = await DictionaryAudioInspector.shared.score(test: audio, testCut: .init(start: 0, end: 0.08), reference: nil, referenceCut: nil, storedVector: [0, 1])
        XCTAssertEqual(score, 0)
        let changed = await DictionaryAudioInspector.shared.score(test: audio, testCut: .init(start: 0.08, end: 0.16), reference: nil, referenceCut: nil, storedVector: [0, 1])
        XCTAssertEqual(changed, 1)
        XCTAssertEqual(audio, original)
        let full = try await DictionaryAudioInspector.shared.wav(audio, cut: nil)
        XCTAssertEqual(full.count, 44 + audio.recordedSampleCount * 2, "Padding must not be played as captured audio")
        let cut = try await DictionaryAudioInspector.shared.wav(audio, cut: .init(start: 0, end: 0.08))
        XCTAssertEqual(cut.count, 44 + 1280 * 2)
        let metrics = await DictionaryAudioInspector.shared.metrics(audio, cut: .init(start: 0, end: 0.16))
        XCTAssertEqual(metrics.leadingQuiet, 0.02, accuracy: 0.001)
        XCTAssertEqual(metrics.trailingQuiet, 0.05, accuracy: 0.001)
    }

    func testAudioInspectionRejectsCrossChunkAndSilentSelections() async {
        let audio = DictionaryAudioInspection(
            samples: Array(repeating: 0, count: 5120),
            recordedSampleCount: 5120,
            frames: [
                .init(offset: 0, frameDuration: 0.08, hiddenSize: 2, values: [1, 0, 1, 0]),
                .init(offset: 0.16, frameDuration: 0.08, hiddenSize: 2, values: [0, 1, 0, 1]),
            ],
            words: [],
            selectedStart: 0,
            selectedEnd: 0.32
        )
        XCTAssertTrue(audio.isValid)
        XCTAssertNil(audio.embedding(start: 0.08, end: 0.24), "Do not pool independent encoder contexts")
        let metrics = await DictionaryAudioInspector.shared.metrics(audio, cut: .init(start: 0, end: 0.32))
        XCTAssertNil(metrics.suggested, "Silent audio must not produce a fabricated word boundary")
    }

    func testTrainingInspectionPersistsSeparatelyAndFollowsEnrollmentLifetime() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("profiles.json")
        let store = PronunciationDictionaryStore(fileURL: url)
        let entryID = UUID()
        var capture = PronunciationEnrollmentCapture(values: [1, 0], sourceFrameCount: 1, modelKey: "parakeet-v2")
        capture.pendingInspection = self.inspectionFixture()
        try await store.upsert(dictionaryEntryID: entryID, label: "word", modelKey: capture.modelKey, enrollments: [capture])
        let initial = await store.allProfiles()
        let id = try XCTUnwrap(initial.first?.enrollments.first?.inspectionID)
        XCTAssertNil(initial.first?.enrollments.first?.pendingInspection)
        XCTAssertNil(initial.first?.enrollments.first?.originalAudioID, "Diagnostics must not change original-audio matching eligibility")
        XCTAssertFalse(try XCTUnwrap(initial.first).isEligibleForMatching)
        XCTAssertNil(initial.first?.matchThreshold)
        let reloaded = PronunciationDictionaryStore(fileURL: url)
        let evidence = try await reloaded.inspection(for: id)
        XCTAssertEqual(evidence, capture.pendingInspection)
        let metadata = try String(contentsOf: url, encoding: .utf8)
        XCTAssertFalse(metadata.contains("samples"), "Do not inflate production profile reads with PCM or encoder matrices")
        for _ in 0..<10 {
            try await store.upsert(dictionaryEntryID: entryID, label: "word", modelKey: capture.modelKey, enrollments: [capture])
        }
        let kept = await store.allProfiles()
        XCTAssertEqual(kept.first?.enrollments.count, 10)
        do { _ = try await store.inspection(for: id); XCTFail("Evicted enrollment evidence must be removed") } catch {}
        let latestID = try XCTUnwrap(kept.first?.enrollments.last?.inspectionID)
        try await store.delete(dictionaryEntryID: entryID)
        do { _ = try await store.inspection(for: latestID); XCTFail("Deleting a word must remove diagnostic audio") } catch {}
    }

    func testInvalidInspectionDoesNotWriteOrChangeProfiles() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PronunciationDictionaryStore(fileURL: directory.appendingPathComponent("profiles.json"))
        let entryID = UUID()
        let legacy = PronunciationEnrollmentCapture(values: [1, 0], sourceFrameCount: 1, modelKey: "parakeet-v2")
        try await store.upsert(dictionaryEntryID: entryID, label: "word", modelKey: legacy.modelKey, enrollments: [legacy])
        let before = await store.allProfiles()
        var invalid = legacy
        var evidence = self.inspectionFixture()
        evidence.recordedSampleCount = Int.max
        invalid.pendingInspection = evidence
        do {
            try await store.upsert(dictionaryEntryID: entryID, label: "word", modelKey: legacy.modelKey, enrollments: [invalid])
            XCTFail("Invalid evidence should fail before activation")
        } catch {}
        let after = await store.allProfiles()
        XCTAssertEqual(after, before)
        XCTAssertNil(after.first?.enrollments.first?.inspectionID)
    }
}

extension CustomDictionaryManualEntryTests {
    func testAudioInspectorRendersWithoutChangingProductionState() async throws {
        var recordingRequests = 0
        let before = SettingsStore.shared.customDictionaryEntries
        let audio = self.inspectionFixture()
        let capture = PronunciationEnrollmentCapture(values: [1, 0], sourceFrameCount: 1, modelKey: "parakeet-v2", inspectionID: UUID())
        let profile = PronunciationDictionaryProfile(
            dictionaryEntryID: UUID(),
            label: "Manimekalai",
            modelKey: "parakeet-v2",
            hiddenSize: 2,
            enrollments: [capture, capture, capture]
        )
        let candidate = DictionaryMatchReport.Candidate(id: "sample", word: profile.label, sampleNumber: 1, enrollmentCount: 1, eligible: false, score: 0.6, start: 0, end: 0.08)
        let report = DictionaryMatchReport(
            createdAt: Date(),
            recordingID: UUID(),
            audioPath: "",
            targetWord: profile.label,
            modelKey: profile.modelKey,
            duration: audio.duration,
            rawTranscript: "word",
            savedTranscript: "word",
            availableProfileCount: 1,
            candidates: [candidate],
            targetSamples: [candidate],
            profiles: [profile],
            inspection: audio
        )
        for width in [420.0, 640.0] {
            for scheme in [ColorScheme.light, .dark] {
                let view = DictionaryAudioInspectionView(report: report, recordingBusy: false, loadReference: { _ in audio }, onRecordMore: { recordingRequests += 1 })
                    .padding(20).frame(width: width)
                    .background(scheme == .dark ? Color(white: 0.12) : Color(white: 0.96))
                    .appTheme(.adaptive(accent: FluidBrandColors.blue, colorScheme: scheme))
                    .environment(\.colorScheme, scheme)
                let host = NSHostingView(rootView: view)
                let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 1250), styleMask: [.titled], backing: .buffered, defer: false)
                window.contentView = host
                window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
                window.orderFrontRegardless()
                try await Task.sleep(for: .milliseconds(450))
                host.layoutSubtreeIfNeeded()
                host.displayIfNeeded()
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                try png.write(to: URL(fileURLWithPath: "/tmp/dictionary-inspector-\(Int(width))-\(scheme).png"))
                window.orderOut(nil)
            }
        }
        XCTAssertEqual(SettingsStore.shared.customDictionaryEntries, before)
        XCTAssertEqual(profile.matchThreshold, nil)
        XCTAssertEqual(recordingRequests, 0, "Loading reference audio must not start training")
    }
}

extension CustomDictionaryManualEntryTests {
    func testTrainingCaptureRetainsAudioWithoutChangingTheEmbedding() async throws {
        #if arch(arm64)
        guard let path = ProcessInfo.processInfo.environment["FV_INSPECTION_AUDIO"] else {
            throw XCTSkip("Opt-in local replay requires FV_INSPECTION_AUDIO and cached Parakeet v2")
        }
        let key = "DictionaryPronunciationDebugCapture"
        let previous = UserDefaults.standard.object(forKey: key)
        defer {
            if let previous { UserDefaults.standard.set(previous, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
        }
        let provider = FluidAudioProvider(modelOverride: .parakeetTDTv2, configureWordBoosting: false)
        try await provider.prepare()
        let samples = try AudioConverter().resampleAudioFile(path: path)
        UserDefaults.standard.set(true, forKey: key)
        let result = try await provider.transcribeDictionaryTraining(samples, capturePronunciation: true)
        let capture = try XCTUnwrap(result.pronunciationEnrollment)
        let evidence = try XCTUnwrap(capture.pendingInspection)
        XCTAssertTrue(evidence.isValid)
        XCTAssertEqual(evidence.samples, samples)
        XCTAssertEqual(evidence.frames.first?.hiddenSize, 1024)
        let vector = try XCTUnwrap(evidence.embedding(start: evidence.selectedStart, end: evidence.selectedEnd))
        XCTAssertEqual(try XCTUnwrap(DictionaryAudioInspection.similarity(vector, capture.values)), 1, accuracy: 0.00_001)
        UserDefaults.standard.set(false, forKey: key)
        let disabled = try await provider.transcribeDictionaryTraining(samples, capturePronunciation: true)
        let disabledCapture = try XCTUnwrap(disabled.pronunciationEnrollment)
        XCTAssertNil(disabledCapture.pendingInspection)
        XCTAssertEqual(try XCTUnwrap(DictionaryAudioInspection.similarity(disabledCapture.values, capture.values)), 1, accuracy: 0.00_001)
        XCTAssertEqual(disabled.text, result.text)
        #else
        throw XCTSkip("Parakeet encoder replay requires Apple Silicon")
        #endif
    }
}

extension CustomDictionaryManualEntryTests {
    func testOneCutComparesEveryEnrollmentWithoutChangingTheCut() async throws {
        let audio = self.inspectionFixture()
        let cut = DictionaryAudioCut(start: 0, end: 0.08)
        let originals: [[Float]] = [[1, 0], [0, 1], [1, 1]]
        let scores = await DictionaryAudioInspector.shared.scores(test: audio, testCut: cut, references: [], referenceCuts: [], storedVectors: originals)
        XCTAssertEqual(scores.count, 3)
        XCTAssertEqual(scores[0], 1)
        XCTAssertEqual(scores[1], 0)
        XCTAssertEqual(try XCTUnwrap(scores[2]), 1 / sqrt(2), accuracy: 0.00_001)
        let moved = await DictionaryAudioInspector.shared.scores(test: audio, testCut: .init(start: 0.08, end: 0.16), references: [], referenceCuts: [], storedVectors: originals)
        XCTAssertEqual(moved[0], 0)
        XCTAssertEqual(moved[1], 1)
        XCTAssertEqual(moved[2], scores[2])
        let adjustedReference = await DictionaryAudioInspector.shared.scores(
            test: audio,
            testCut: cut,
            references: [nil, audio, nil],
            referenceCuts: [nil, cut, nil],
            storedVectors: originals
        )
        XCTAssertEqual(adjustedReference[0], scores[0])
        XCTAssertEqual(adjustedReference[1], 1)
        XCTAssertEqual(adjustedReference[2], scores[2])
        XCTAssertEqual(cut, DictionaryAudioCut(start: 0, end: 0.08), "Loading or adjusting a reference cannot reset the user's test cut")
        XCTAssertEqual(originals, [[1, 0], [0, 1], [1, 1]])
        let invalid = await DictionaryAudioInspector.shared.scores(test: audio, testCut: .init(start: 0.08, end: 0.08), references: [], referenceCuts: [], storedVectors: originals)
        XCTAssertEqual(invalid.count, 3)
        XCTAssertTrue(invalid.allSatisfy { $0 == nil })
    }

    func testAddingContextCanRaiseSimilarityWithoutImprovingTheWordCut() async throws {
        let audio = self.inspectionFixture()
        let clean = await DictionaryAudioInspector.shared.scores(test: audio, testCut: .init(start: 0, end: 0.08), references: [], referenceCuts: [], storedVectors: [[1, 1]])
        let withContext = await DictionaryAudioInspector.shared.scores(test: audio, testCut: .init(start: 0, end: 0.16), references: [], referenceCuts: [], storedVectors: [[1, 1]])
        XCTAssertGreaterThan(try XCTUnwrap(withContext[0]), try XCTUnwrap(clean[0]), "Mean-pooled similarity is not a measure of word-boundary correctness")
    }
}

extension CustomDictionaryManualEntryTests {
    func testEdgeTrimmingPreservesQuietInsideAndOriginalSamples() throws {
        let samples = [Float](repeating: 0, count: 16_000) + [Float](repeating: 0.1, count: 3200)
            + [Float](repeating: 0, count: 3200) + [Float](repeating: 0.1, count: 3200)
            + [Float](repeating: 0, count: 16_000)
        let range = try XCTUnwrap(DictionaryPronunciationExperiment.trimmedRange(samples))
        XCTAssertEqual(range, 14_080..<27_520)
        XCTAssertEqual(Array(samples[19_200..<22_400]), [Float](repeating: 0, count: 3200))
        XCTAssertNil(DictionaryPronunciationExperiment.trimmedRange([Float](repeating: 0, count: 3200)))
        XCTAssertNil(DictionaryPronunciationExperiment.trimmedRange(samples, within: -1..<10))
        XCTAssertEqual(samples.count, 41_600)
    }

    func testRelativeCalibrationUsesPairwiseAverageAndOneNormalizedCenter() throws {
        let vectors: [[Float]] = [[1, 0], [0.8, 0.6], [0.8, -0.6]]
        let result = try XCTUnwrap(DictionaryPronunciationExperiment.calibration(vectors))
        XCTAssertEqual(result.baseline, (0.8 + 0.8 + 0.28) / 3, accuracy: 0.00_001)
        XCTAssertEqual(result.center[0], 1, accuracy: 0.00_001)
        XCTAssertEqual(result.center[1], 0, accuracy: 0.00_001)
        XCTAssertEqual(Float(0.63) / Float(0.9), 0.7, accuracy: 0.00_001)
        XCTAssertNil(DictionaryPronunciationExperiment.calibration([[0, 0], [1, 0], [1, 0]]))
        XCTAssertNil(DictionaryPronunciationExperiment.calibration([[1], [1, 0], [1, 0]]))
        XCTAssertNil(DictionaryPronunciationExperiment.calibration([[1, 0], [1, 0]]))
    }

    func testEdgeCaptureFieldsPersistWithoutDiagnosticAudio() throws {
        var capture = PronunciationEnrollmentCapture(values: [1, 0], sourceFrameCount: 20, modelKey: "test")
        capture.edgeEmbedding = [0.8, 0.6]
        capture.edgeFrameCount = 10
        let decoded = try JSONDecoder().decode(PronunciationEnrollmentCapture.self, from: JSONEncoder().encode(capture))
        XCTAssertEqual(decoded.edgeEmbedding, capture.edgeEmbedding)
        XCTAssertEqual(decoded.edgeFrameCount, 10)
        XCTAssertNil(decoded.pendingInspection)
        XCTAssertEqual(decoded.values, [1, 0])
    }
}

extension CustomDictionaryManualEntryTests {
    func testEdgeMatchingRealAudioReplay() async throws {
        #if arch(arm64)
        guard let directory = ProcessInfo.processInfo.environment["FV_EDGE_REPLAY_DIR"] else {
            throw XCTSkip("Local-only audio replay requires FV_EDGE_REPLAY_DIR")
        }
        struct Clip: Decodable { let id: String; let path: String; let kind: String }
        let clips = try JSONDecoder().decode([Clip].self, from: Data(contentsOf: URL(fileURLWithPath: directory).appendingPathComponent("clips.json")))
        let keys = ["DictionaryEdgeMatchingEnabled", "DictionaryPronunciationDebugCapture"]
        let previous = keys.map { UserDefaults.standard.object(forKey: $0) }
        defer { for (key, value) in zip(keys, previous) {
            if let value { UserDefaults.standard.set(value, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
        } }
        UserDefaults.standard.set(true, forKey: keys[0])
        UserDefaults.standard.set(false, forKey: keys[1])
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = PronunciationDictionaryStore(fileURL: folder.appendingPathComponent("profiles.json"))
        let entry = SettingsStore.CustomDictionaryEntry(triggers: ["manimekalai"], replacement: "Manimekalai")
        let provider = FluidAudioProvider(
            modelOverride: .parakeetTDTv2,
            configureWordBoosting: false,
            enhancementOptions: FluidAudioProviderEnhancementOptions(experimentalUnifiedFinalEnabled: false, pronunciationMatchingEnabled: true, customDictionaryEntries: [entry]),
            pronunciationStore: store
        )
        try await provider.prepare()
        var captures: [PronunciationEnrollmentCapture] = []
        for clip in clips where clip.kind == "reference" {
            let samples = try AudioConverter().resampleAudioFile(path: clip.path)
            let result = try await provider.transcribeDictionaryTraining(samples, capturePronunciation: true)
            let capture = try XCTUnwrap(result.pronunciationEnrollment)
            XCTAssertEqual(capture.edgeEmbedding?.count, 1024)
            XCTAssertNil(capture.pendingInspection)
            captures.append(capture)
        }
        try await store.upsert(dictionaryEntryID: entry.id, label: entry.replacement, modelKey: "parakeet-v2", enrollments: captures)
        let profiles = await store.profiles(modelKey: "parakeet-v2")
        XCTAssertEqual(DictionaryPronunciationReferences.make(profiles: profiles).count, 1)
        for clip in clips where clip.kind != "reference" {
            let result = try await provider.transcribeFinal(AudioConverter().resampleAudioFile(path: clip.path))
            print("EDGE_REPLAY \(clip.id) \(clip.kind): \(result.text)")
            if clip.kind == "negative" { XCTAssertFalse(result.text.lowercased().contains("manimekalai"), clip.id) } else {
                XCTAssertTrue(result.text.lowercased().contains("manimekalai"), clip.id)
                XCTAssertFalse(result.text.lowercased().contains("megala"), "Must replace the complete misheard name")
            }
        }
        UserDefaults.standard.set(false, forKey: keys[0])
        XCTAssertEqual(DictionaryPronunciationReferences.make(profiles: profiles).count, 3)
        #endif
    }
}

extension CustomDictionaryManualEntryTests {
    func testDictionaryDebugCaptureSwitchStopsNewWrites() async throws {
        let key = "DictionaryPronunciationDebugCapture"
        let previous = UserDefaults.standard.object(forKey: key)
        defer { if let previous { UserDefaults.standard.set(previous, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) } }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let archive = DictionaryPronunciationDebugArchive(directory: root)
        UserDefaults.standard.set(false, forKey: key)
        await archive.save(kind: "test", model: "test", samples: [0.1], transcript: "test", profiles: [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        UserDefaults.standard.set(true, forKey: key)
        await archive.save(kind: "test", model: "test", samples: [0.1], transcript: "test", profiles: [])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).count, 1)
        UserDefaults.standard.set(false, forKey: key)
        await archive.save(kind: "test", model: "test", samples: [0.1], transcript: "test", profiles: [])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).count, 1)
    }
}

#if arch(arm64)
extension CustomDictionaryManualEntryTests {
    /// Opt-in local replay uses saved audio read-only; never changes the user's dictionary.
    func testParakeetFamilySavedAudioReplay() async throws {
        guard ProcessInfo.processInfo.environment["FV_DICTIONARY_FAMILY_REPLAY"] == "1" else {
            throw XCTSkip("Set FV_DICTIONARY_FAMILY_REPLAY=1 to replay local dictionary audio")
        }
        let profiles = await PronunciationDictionaryStore.shared.allProfiles()
        let source = try XCTUnwrap(profiles.first {
            $0.modelKey == "parakeet-v2" && $0.hasTemporalRecordings && $0.enrollments.count >= 3
        })
        let audioID = try XCTUnwrap(source.enrollments.last?.inspectionID)
        let audio = try await PronunciationDictionaryStore.shared.inspection(for: audioID)
        let samples = Array(audio.samples.prefix(audio.recordedSampleCount))
        var entryIDs = Set<UUID>()
        let entries = profiles.filter { entryIDs.insert($0.dictionaryEntryID).inserted }.map {
            SettingsStore.CustomDictionaryEntry(id: $0.dictionaryEntryID, triggers: [], replacement: $0.label)
        }
        let provider = FluidAudioProvider(
            modelOverride: .fluidParakeetMini,
            configureWordBoosting: false,
            enhancementOptions: FluidAudioProviderEnhancementOptions(experimentalUnifiedFinalEnabled: false, pronunciationMatchingEnabled: true, customDictionaryEntries: entries)
        )
        try await provider.prepare()
        await provider.pronunciationReferencePreparationTask?.value
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Resources/dictation_fixture.wav")
        let negativeSamples = try AudioConverter().resampleAudioFile(path: fixture.path)
        DictionaryMatcherExperiment.setEnabled(false)
        let baselinePositive = try await provider.transcribeFinal(samples)
        let baselineNegative = try await provider.transcribeFinal(negativeSamples)
        DictionaryMatcherExperiment.setEnabled(true)
        provider.resetStreamingPreviewCache()
        let positive = try await provider.transcribeFinal(samples)
        print("FAMILY_REPLAY source=\(source.modelKey) target=\(provider.pronunciationModelKeyForTesting) expected=\(source.label) baseline=\(baselinePositive.text) output=\(positive.text)")
        XCTAssertTrue(positive.text.localizedCaseInsensitiveContains(source.label))
        let negative = try await provider.transcribeFinal(negativeSamples)
        print("FAMILY_REPLAY negative=\(negative.text)")
        XCTAssertEqual(negative.text, baselineNegative.text, "The complete saved dictionary must leave unrelated speech unchanged")
    }
}
#endif

// Merge regressions live in this existing native target so they exercise production stores,
// settings and UI actions rather than a source projection. All filesystem data is synthetic.
private actor CorrectionArchiveSaveGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var isOpen = false
    func wait() async {
        if self.isOpen { return }
        await withCheckedContinuation { self.continuation = $0 }
    }
    func open() { self.isOpen = true; self.continuation?.resume(); self.continuation = nil }
}

extension CustomDictionaryManualEntryTests {
    private func withSyntheticArchiveProfile(
        _ body: (PrivateProfileSnapshot, DictionaryCorrectionArchiveSaveCoordinator) async throws -> Void
    ) async throws {
        let original = PrivateProfileStorage.current
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ArchiveMerge-\(UUID())")
        let profile = PrivateProfileSnapshot(id: "archive-test-\(UUID())", context: nil, generation: UUID(),
            rootDirectory: root, legacyRootDirectory: root, isReadable: true)
        PrivateProfileStorage.select(profile)
        let coordinator = DictionaryCorrectionArchiveSaveCoordinator()
        defer {
            PrivateProfileStorage.select(original)
            UserDefaults().removePersistentDomain(forName: AppBrand.storageNamespace + ".private-profile." + profile.id)
            try? FileManager.default.removeItem(at: root)
        }
        do { try await body(profile, coordinator) }
        catch { await coordinator.retireAndJoin(); throw error }
        await coordinator.retireAndJoin()
    }

    private func archiveCandidate(admission: DictionaryCorrectionArchiveAdmission?) throws -> AutomaticDictionaryCorrectionCandidate {
        var candidate = AutomaticDictionaryCorrectionCandidate(heardText: "Ёжик", correctedText: "Ёжики")
        let recording = try XCTUnwrap(DictionaryCorrectionRecording(model: "synthetic", rawTranscript: "Ёжик 🦔",
            samples: [0, 0.25, -0.5, 0], archiveAdmission: admission))
        let before = "PRIVATE PREFIX Ёжик 🦔 PRIVATE SUFFIX"
        candidate.trainingExample = try XCTUnwrap(DictionaryCorrectionExample.make(id: candidate.id, recording: recording,
            before: before, after: before.replacingOccurrences(of: "Ёжик", with: "Ёжики"),
            insertedRange: (before as NSString).range(of: "Ёжик 🦔"), heardWord: candidate.heardText, correctedWord: candidate.correctedText))
        return candidate
    }

    func testArchiveConsentDefaultsOffIsProfileScopedAndCannotBeGrantedRetroactively() async throws {
        try await self.withSyntheticArchiveProfile { profile, coordinator in
            XCTAssertFalse(SettingsStore.shared.dictionaryCorrectionArchiveEnabled)
            XCTAssertNil(DictionaryCorrectionArchiveAdmission.capture(filePersistenceAllowed: true))
            let candidate = try self.archiveCandidate(admission: nil)
            SettingsStore.shared.dictionaryCorrectionArchiveEnabled = true
            XCTAssertNil(DictionaryCorrectionArchiveAdmission.capture(filePersistenceAllowed: false), "Strict no-file admission denies archival")
            let saved = expectation(description: "Only dictionary text saved")
            let forbidden = expectation(description: "Earlier audio never enrolled")
            forbidden.isInverted = true
            let session = AutomaticDictionaryTrainingSession(candidate: candidate, asr: AppServices.shared.asr,
                archiveExample: { _ in forbidden.fulfill() }, archiveSaves: coordinator)
            session.onSuccess = { saved.fulfill() }
            session.addOnlyCorrection()
            await fulfillment(of: [saved, forbidden], timeout: 0.1)
            XCTAssertTrue(SettingsStore.shared.customDictionaryEntries.contains { $0.replacement == candidate.correctedText })
            XCTAssertFalse(FileManager.default.fileExists(atPath: profile.rootDirectory.path))
            // A new generation of the same account retains preferences, but cannot accept old PCM.
            let admitted = try XCTUnwrap(DictionaryCorrectionArchiveAdmission.capture(filePersistenceAllowed: true))
            let nextGeneration = PrivateProfileSnapshot(id: profile.id, context: nil, generation: UUID(),
                rootDirectory: profile.rootDirectory, legacyRootDirectory: profile.legacyRootDirectory, isReadable: true)
            PrivateProfileStorage.select(nextGeneration)
            XCTAssertTrue(SettingsStore.shared.dictionaryCorrectionArchiveEnabled)
            let nextOwner = DictionaryCorrectionArchiveSaveCoordinator()
            let old = try XCTUnwrap(try self.archiveCandidate(admission: admitted).trainingExample)
            XCTAssertFalse(nextOwner.accept(old, archive: { _ in forbidden.fulfill() }))
            await nextOwner.retireAndJoin()
            PrivateProfileStorage.select(profile)
        }
    }

    func testArchiveProfileTransitionJoinsAcceptedSaveAndSuppressesStalePresentation() async throws {
        try await self.withSyntheticArchiveProfile { _, coordinator in
            SettingsStore.shared.dictionaryCorrectionArchiveEnabled = true
            let admission = try XCTUnwrap(DictionaryCorrectionArchiveAdmission.capture(filePersistenceAllowed: true))
            let candidate = try self.archiveCandidate(admission: admission)
            // Turning the setting off does not mutate the already captured admission.
            SettingsStore.shared.dictionaryCorrectionArchiveEnabled = false
            let gate = CorrectionArchiveSaveGate()
            let entered = expectation(description: "Accepted save started")
            let stored = expectation(description: "Cancellation-ignoring store finished")
            let forbidden = expectation(description: "Retired UI receives no completion")
            forbidden.isInverted = true
            let example = try XCTUnwrap(candidate.trainingExample)
            XCTAssertTrue(coordinator.accept(example, archive: { _ in
                entered.fulfill()
                await gate.wait()
                stored.fulfill()
            }, completion: { _ in forbidden.fulfill() }))
            await fulfillment(of: [entered], timeout: 1)
            var joined = false
            let retirement = Task { @MainActor in await coordinator.retireAndJoin(); joined = true }
            for _ in 0..<10 { await Task.yield() }
            XCTAssertFalse(joined, "Retirement cannot release the original owner while its store is still writing")
            XCTAssertFalse(coordinator.accept(example, archive: { _ in forbidden.fulfill() }))
            await gate.open()
            await retirement.value
            XCTAssertTrue(joined)
            await fulfillment(of: [stored, forbidden], timeout: 0.1)
        }
    }

    func testAutomaticCommitArchivesWithPronunciationOffAndRejectsForeignReceipts() async throws {
        try await self.withSyntheticArchiveProfile { profile, coordinator in
            SettingsStore.shared.dictionaryCorrectionArchiveEnabled = true
            SettingsStore.shared.pronunciationMatchingEnabled = false
            let candidate = try self.archiveCandidate(admission: DictionaryCorrectionArchiveAdmission.capture(filePersistenceAllowed: true))
            let entry = SettingsStore.CustomDictionaryEntry(triggers: [candidate.heardText], replacement: candidate.correctedText)
            SettingsStore.shared.customDictionaryEntries = [entry]
            let receipt = DictionaryAudioLearningService.SavedCorrection(id: candidate.id, entry: entry,
                heardText: candidate.heardText, correctedText: candidate.correctedText, profile: profile, createdEntry: true,
                audioWasSaved: false)
            let saved = expectation(description: "Automatic word-only commit archives independently")
            XCTAssertTrue(AutomaticDictionaryCorrectionTracker.archiveCommittedCorrection(candidate, receipt: receipt,
                coordinator: coordinator, archive: { _ in saved.fulfill() }))
            await fulfillment(of: [saved], timeout: 1)
            let foreignProfile = PrivateProfileSnapshot(id: "foreign", context: nil, generation: UUID(),
                rootDirectory: profile.rootDirectory.appendingPathComponent("foreign"), legacyRootDirectory: profile.rootDirectory,
                isReadable: true)
            let foreign = DictionaryAudioLearningService.SavedCorrection(id: candidate.id, entry: entry,
                heardText: candidate.heardText, correctedText: candidate.correctedText, profile: foreignProfile, createdEntry: true)
            XCTAssertFalse(AutomaticDictionaryCorrectionTracker.archiveCommittedCorrection(candidate, receipt: foreign,
                coordinator: coordinator, archive: { _ in XCTFail("Foreign receipt archived") }))
            var mismatched = candidate
            mismatched.trainingExample = nil
            XCTAssertFalse(AutomaticDictionaryCorrectionTracker.archiveCommittedCorrection(mismatched, receipt: receipt,
                coordinator: coordinator, archive: { _ in XCTFail("Missing captured evidence archived") }))
        }
    }

    func testArchiveRejectsOtherProfileAndBoundsAcceptedPCM() async throws {
        try await self.withSyntheticArchiveProfile { profile, _ in
            SettingsStore.shared.dictionaryCorrectionArchiveEnabled = true
            let candidate = try self.archiveCandidate(admission: DictionaryCorrectionArchiveAdmission.capture(filePersistenceAllowed: true))
            let example = try XCTUnwrap(candidate.trainingExample)
            let limited = DictionaryCorrectionArchiveSaveCoordinator(maximumPendingBytes: 15)
            XCTAssertFalse(limited.accept(example, archive: { _ in XCTFail("Byte limit bypassed") }))
            await limited.retireAndJoin()
            let one = DictionaryCorrectionArchiveSaveCoordinator(maximumPendingBytes: 16, maximumPendingSaves: 1)
            let gate = CorrectionArchiveSaveGate()
            XCTAssertTrue(one.accept(example, archive: { _ in await gate.wait() }))
            XCTAssertFalse(one.accept(example, archive: { _ in XCTFail("Pending count limit bypassed") }))
            await gate.open()
            await one.retireAndJoin()
            let other = PrivateProfileSnapshot(id: "other-\(UUID())", context: nil, generation: UUID(),
                rootDirectory: profile.rootDirectory.appendingPathComponent("other"), legacyRootDirectory: profile.rootDirectory,
                isReadable: true)
            PrivateProfileStorage.select(other)
            XCTAssertFalse(SettingsStore.shared.dictionaryCorrectionArchiveEnabled, "No inheritance from the previous profile")
            let otherOwner = DictionaryCorrectionArchiveSaveCoordinator()
            XCTAssertFalse(otherOwner.accept(example, archive: { _ in XCTFail("Cross-profile admission accepted") }))
            await otherOwner.retireAndJoin()
            PrivateProfileStorage.select(profile)
        }
    }

    func testNativeArchiveRoundTripValidatesExistingPairAndDeniesUnadmittedPCM() async throws {
        try await self.withSyntheticArchiveProfile { profile, _ in
            SettingsStore.shared.dictionaryCorrectionArchiveEnabled = true
            let candidate = try self.archiveCandidate(admission: DictionaryCorrectionArchiveAdmission.capture(filePersistenceAllowed: true))
            let example = try XCTUnwrap(candidate.trainingExample)
            let store = DictionaryCorrectionArchive.scoped(to: profile)
            try await store.saveAccepted(example)
            let folder = profile.rootDirectory.appendingPathComponent("Dictionary/TrainingExamples/\(example.id)")
            let jsonURL = folder.appendingPathComponent("example.json")
            let audioURL = folder.appendingPathComponent("audio.wav")
            let original = try Data(contentsOf: jsonURL)
            let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
            let metadata = try decoder.decode(DictionaryCorrectionArchive.Metadata.self, from: original)
            XCTAssertEqual(metadata.profileID, profile.id)
            XCTAssertEqual(metadata.profileGeneration, profile.generation)
            XCTAssertEqual(metadata.originalText, "Ёжик 🦔")
            XCTAssertFalse(String(decoding: original, as: UTF8.self).contains("PRIVATE"))
            let file = try AVAudioFile(forReading: audioURL)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4))
            try file.read(into: buffer)
            XCTAssertEqual(Array(UnsafeBufferPointer(start: buffer.floatChannelData?[0], count: Int(buffer.frameLength))), example.recording.samples)
            try await store.saveAccepted(example)
            try Data("broken metadata".utf8).write(to: jsonURL)
            do { try await store.saveAccepted(example); XCTFail("Damaged pair was accepted") } catch {}
            XCTAssertEqual(try Data(contentsOf: jsonURL), Data("broken metadata".utf8))
            try original.write(to: jsonURL)
            let foreign = DictionaryCorrectionExample(id: example.id, recording: example.recording, originalText: "Foreign",
                correctedText: example.correctedText, heardWord: example.heardWord, correctedWord: example.correctedWord)
            do { try await store.saveAccepted(foreign); XCTFail("Foreign existing pair accepted") } catch {}
            XCTAssertEqual(try Data(contentsOf: jsonURL), original)
            let denied = try XCTUnwrap(try self.archiveCandidate(admission: nil).trainingExample)
            do { try await store.saveAccepted(denied); XCTFail("Unadmitted PCM reached disk") }
            catch { XCTAssertEqual(error as? DictionaryCorrectionArchive.ArchiveError, .notAuthorized) }
            XCTAssertFalse(FileManager.default.fileExists(atPath: folder.deletingLastPathComponent().appendingPathComponent(denied.id.uuidString).path))
        }
    }

    func testHistoryRepeatImportKeepsSQLiteEditsAndCannotResurrectClearedIDs() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("HistoryMerge-\(UUID())")
        let suite = "HistoryMerge-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) }
        let key = "TranscriptionHistoryEntries", url = root.appendingPathComponent("history.sqlite3")
        let first = TranscriptionHistoryEntry(timestamp: Date(timeIntervalSince1970: 1), rawText: "source", processedText: "source",
            appName: "Synthetic", windowTitle: "Synthetic", wasAIProcessed: false)
        let newer = TranscriptionHistoryEntry(timestamp: Date(timeIntervalSince1970: 2), rawText: "new", processedText: "new",
            appName: "Synthetic", windowTitle: "Synthetic", wasAIProcessed: false)
        let original = try JSONEncoder().encode([first])
        defaults.set(original, forKey: key)
        let writer = TranscriptionHistoryWriter(defaults: defaults, url: url)
        let loaded = try await writer.load()
        XCTAssertEqual(loaded, [first])
        var starred = first; starred.isStarred = true
        let saveError = await withCheckedContinuation { continuation in
            writer.write(upserts: [starred]) { continuation.resume(returning: $0) }
        }
        XCTAssertNil(saveError)
        defaults.set(try JSONEncoder().encode([first, newer]), forKey: key)
        let merged = try await writer.load()
        XCTAssertEqual(merged, [newer, starred])
        let cleared = await withCheckedContinuation { continuation in
            writer.write(upserts: [], replacing: true) { continuation.resume(returning: $0) }
        }
        XCTAssertNil(cleared)
        defaults.set(original, forKey: key)
        let replay = try await TranscriptionHistoryWriter(defaults: defaults, url: url).load()
        XCTAssertTrue(replay.isEmpty)
        let unseen = TranscriptionHistoryEntry(timestamp: Date(timeIntervalSince1970: 3), rawText: "unseen", processedText: "unseen",
            appName: "Synthetic", windowTitle: "Synthetic", wasAIProcessed: false)
        defaults.set(try JSONEncoder().encode([first, newer, unseen]), forKey: key)
        let changed = try await TranscriptionHistoryWriter(defaults: defaults, url: url).load()
        XCTAssertEqual(changed, [unseen])
        defaults.set(Data("unreadable bytes".utf8), forKey: key)
        let valid = try await writer.load()
        XCTAssertEqual(valid, [unseen], "Unreadable legacy must not hide valid SQLite rows")
        XCTAssertEqual(defaults.data(forKey: key), Data("unreadable bytes".utf8))
        let pending = await writer.pendingLegacyHistory()
        XCTAssertTrue(pending)
    }
}

extension CustomDictionaryManualEntryTests {
    func testArchiveQueueLeaseReleasesDroppedPCMAndTransfersOnlyOnce() async throws {
        try await self.withSyntheticArchiveProfile { _, _ in
            SettingsStore.shared.dictionaryCorrectionArchiveEnabled = true
            let example = try XCTUnwrap(try self.archiveCandidate(admission: DictionaryCorrectionArchiveAdmission.capture(filePersistenceAllowed: true)).trainingExample)
            let owner = DictionaryCorrectionArchiveSaveCoordinator(maximumPendingBytes: 16, maximumPendingSaves: 1)
            var pending = owner.holdForCommit(example)
            XCTAssertNotNil(pending)
            XCTAssertNil(owner.holdForCommit(example), "Queued clips participate in the same byte/count limit as accepted saves")
            pending = nil
            let replacement = try XCTUnwrap(owner.holdForCommit(example), "Dropping a cancelled queue callback releases its optional phrase PCM")
            let saved = expectation(description: "Reserved example transferred")
            XCTAssertTrue(owner.acceptHeld(replacement, archive: { _ in saved.fulfill() }))
            XCTAssertFalse(owner.acceptHeld(replacement, archive: { _ in XCTFail("Duplicate commit reused a lease") }))
            await fulfillment(of: [saved], timeout: 1)
            await owner.retireAndJoin()
        }
    }

    func testHistoryConcealDuringLoadPreservesLegacySnapshotForOriginalProfile() async throws {
        try await self.withSyntheticArchiveProfile { profile, _ in
            let suite = "HistoryConceal-\(UUID())", key = "TranscriptionHistoryEntries"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite); PrivateProfileStorage.select(profile) }
            let entry = TranscriptionHistoryEntry(timestamp: Date(), rawText: "synthetic", processedText: "synthetic",
                appName: "Fixture", windowTitle: "Fixture", wasAIProcessed: false)
            let bytes = try JSONEncoder().encode([entry])
            defaults.set(bytes, forKey: key)
            let writer = TranscriptionHistoryWriter(defaults: defaults, profile: profile, didReadSnapshot: {
                PrivateProfileStorage.conceal(generation: UUID())
            })
            do { _ = try await writer.load(); XCTFail("Concealed load became visible") } catch is CancellationError {} catch { throw error }
            XCTAssertEqual(defaults.data(forKey: key), bytes, "A concealed defaults source is not an empty migration or permission to retire bytes")
            let pending = await writer.pendingLegacyHistory()
            XCTAssertTrue(pending)
            PrivateProfileStorage.select(profile)
            let reloaded = try await TranscriptionHistoryWriter(defaults: defaults, profile: profile).load()
            XCTAssertEqual(reloaded, [entry])
            XCTAssertNil(defaults.data(forKey: key))
        }
    }

    func testHistoryRecoveryDefersActiveWritesRejectsLinksAndVerifiesOriginalBytes() async throws {
        try await self.withSyntheticArchiveProfile { profile, _ in
            let suite = "HistoryRecovery-\(UUID())", key = "TranscriptionHistoryEntries"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let original = Data("synthetic unreadable legacy".utf8)
            defaults.set(original, forKey: key)
            let writer = TranscriptionHistoryWriter(defaults: defaults, profile: profile)
            let rows = try await writer.load()
            XCTAssertTrue(rows.isEmpty)
            let audioFolder = profile.rootDirectory.appendingPathComponent("DictationAudioHistory")
            try FileManager.default.createDirectory(at: audioFolder, withIntermediateDirectories: true)
            let pcm = Data([0, 1, 2, 3])
            let originalAudio = audioFolder.appendingPathComponent("unindexed.wav")
            try pcm.write(to: originalAudio)
            let admission = try writer.admitRecordingWrite(entryID: UUID(), saveGeneration: 0)
            do { _ = try await writer.archiveUnreadableLegacyHistory(); XCTFail("Recovery ran before admitted work joined") } catch {}
            XCTAssertEqual(defaults.data(forKey: key), original)
            try await writer.finish(admission)
            let link = audioFolder.appendingPathComponent("unsafe.wav")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: originalAudio)
            do { _ = try await writer.archiveUnreadableLegacyHistory(); XCTFail("Linked audio entered recovery") } catch {}
            XCTAssertEqual(defaults.data(forKey: key), original)
            try FileManager.default.removeItem(at: link)
            let recovery = try await writer.archiveUnreadableLegacyHistory()
            XCTAssertEqual(try Data(contentsOf: recovery.appendingPathComponent("legacy-0.json")), original)
            XCTAssertEqual(try Data(contentsOf: recovery.appendingPathComponent("audio/unindexed.wav")), pcm)
            XCTAssertEqual(try Data(contentsOf: originalAudio), pcm, "Recovery itself never deletes original audio")
            XCTAssertNil(defaults.data(forKey: key), "Only verified copies authorize retiring unreadable defaults")
        }
    }

    func testArchiveBackupFieldRoundTripAndOlderPayloadDecoding() async throws {
        try await self.withSyntheticArchiveProfile { _, _ in
            var payload = SettingsStore.shared.makeBackupPayload()
            payload.dictionaryCorrectionArchiveEnabled = true
            let encoder = JSONEncoder(), decoder = JSONDecoder()
            let encoded = try encoder.encode(payload)
            let roundTrip = try decoder.decode(SettingsBackupPayload.self, from: encoded)
            XCTAssertEqual(roundTrip.dictionaryCorrectionArchiveEnabled, true)
            var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
            object.removeValue(forKey: "dictionaryCorrectionArchiveEnabled")
            let old = try decoder.decode(SettingsBackupPayload.self, from: JSONSerialization.data(withJSONObject: object))
            XCTAssertNil(old.dictionaryCorrectionArchiveEnabled)
        }
    }
}

private final class ConcealingHistoryRecoveryDefaults: UserDefaults, @unchecked Sendable {
    private let didRetire: @Sendable () -> Void
    init?(suiteName: String, didRetire: @escaping @Sendable () -> Void) {
        self.didRetire = didRetire
        super.init(suiteName: suiteName)
    }
    override func removeObject(forKey key: String) {
        super.removeObject(forKey: key)
        if key == "TranscriptionHistoryEntries" { self.didRetire() }
    }
}

extension CustomDictionaryManualEntryTests {
    func testRecoveryPreservesVerifiedExportIfVisibilityClosesDuringKeyRetirement() async throws {
        try await self.withSyntheticArchiveProfile { profile, _ in
            let ownSuite = "RecoveryFirst-\(UUID())", otherSuite = "RecoveryOther-\(UUID())"
            let own = try XCTUnwrap(ConcealingHistoryRecoveryDefaults(suiteName: ownSuite, didRetire: {
                PrivateProfileStorage.conceal(generation: UUID())
            }))
            let other = try XCTUnwrap(UserDefaults(suiteName: otherSuite))
            defer {
                own.removePersistentDomain(forName: ownSuite); other.removePersistentDomain(forName: otherSuite)
                PrivateProfileStorage.select(profile)
            }
            let key = "TranscriptionHistoryEntries", firstBytes = Data("synthetic first corrupt source".utf8)
            let otherBytes = Data("synthetic second corrupt source".utf8)
            own.set(firstBytes, forKey: key); other.set(otherBytes, forKey: key)
            let writer = TranscriptionHistoryWriter(defaults: own, url: profile.rootDirectory.appendingPathComponent("history.sqlite3"),
                profile: profile, otherInstallDefaults: [other])
            _ = try await writer.load()
            do { _ = try await writer.archiveUnreadableLegacyHistory(); XCTFail("Visibility closed during retirement") }
            catch is CancellationError {} catch { throw error }
            XCTAssertNil(own.data(forKey: key))
            XCTAssertEqual(other.data(forKey: key), otherBytes)
            let exports = try FileManager.default.contentsOfDirectory(at: profile.rootDirectory.appendingPathComponent("History Recovery"), includingPropertiesForKeys: nil)
            XCTAssertEqual(exports.count, 1, "Partial retirement cannot delete its verified recovery directory")
            let export = try XCTUnwrap(exports.first)
            XCTAssertEqual(try Data(contentsOf: export.appendingPathComponent("legacy-0.json")), firstBytes)
            XCTAssertEqual(try Data(contentsOf: export.appendingPathComponent("legacy-1.json")), otherBytes)
        }
    }
}

extension CustomDictionaryManualEntryTests {
    private func makePreAccountingHistoryDatabase(at url: URL, source: Data) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var handle: OpaquePointer?
        let status = sqlite3_open(url.path, &handle)
        defer { if let handle { sqlite3_close(handle) } }
        XCTAssertEqual(status, SQLITE_OK)
        let database = try XCTUnwrap(handle)
        let digest = SHA256.hash(data: source).map { String(format: "%02x", $0) }.joined()
        let sql = """
        CREATE TABLE history (id TEXT PRIMARY KEY, payload BLOB NOT NULL);
        CREATE TABLE metadata (key TEXT PRIMARY KEY);
        INSERT INTO metadata(key) VALUES ('legacy_imported');
        INSERT INTO metadata(key) VALUES ('legacy_source_sha256:\(digest)');
        """
        XCTAssertEqual(sqlite3_exec(database, sql, nil, nil, nil), SQLITE_OK)
    }

    func testPreAccountingClearDefersAmbiguousSourceUntilExactDigestRebuildsDeletionLedger() async throws {
        try await self.withSyntheticArchiveProfile { profile, _ in
            let suite = "HistoryPreAccounting-\(UUID())", key = "TranscriptionHistoryEntries"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let old = TranscriptionHistoryEntry(timestamp: Date(timeIntervalSince1970: 1), rawText: "cleared", processedText: "cleared",
                appName: "Fixture", windowTitle: "Fixture", wasAIProcessed: false)
            let new = TranscriptionHistoryEntry(timestamp: Date(timeIntervalSince1970: 2), rawText: "new", processedText: "new",
                appName: "Fixture", windowTitle: "Fixture", wasAIProcessed: false)
            let original = try JSONEncoder().encode([old])
            let changed = try JSONEncoder().encode([new, old])
            let url = profile.rootDirectory.appendingPathComponent("history.sqlite3")
            // A previous Pichi version cleared SQLite rows but retained only a source digest.
            try self.makePreAccountingHistoryDatabase(at: url, source: original)
            defaults.set(changed, forKey: key)
            let writer = TranscriptionHistoryWriter(defaults: defaults, url: url, profile: profile)
            let ambiguous = try await writer.load()
            XCTAssertTrue(ambiguous.isEmpty, "A changed snapshot cannot distinguish new rows from pre-upgrade deletions")
            XCTAssertEqual(defaults.data(forKey: key), changed, "Defer ambiguous originals instead of silently deleting or restoring them")
            defaults.set(original, forKey: key)
            let exact = try await writer.load()
            XCTAssertTrue(exact.isEmpty, "The old digest proves these absent IDs were already cleared")
            XCTAssertNil(defaults.data(forKey: key))
            defaults.set(changed, forKey: key)
            let resolved = try await writer.load()
            XCTAssertEqual(resolved, [new], "Once original source IDs are accounted, unseen rows can import safely")
        }
    }

    func testAmbiguousReadableLegacyCanBeExportedWithoutRestoringDeletedRows() async throws {
        try await self.withSyntheticArchiveProfile { profile, _ in
            let suite = "HistoryAmbiguousExport-\(UUID())", key = "TranscriptionHistoryEntries"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let old = TranscriptionHistoryEntry(timestamp: Date(), rawText: "cleared", processedText: "cleared",
                appName: "Fixture", windowTitle: "Fixture", wasAIProcessed: false)
            var changed = old; changed.isStarred = true
            let original = try JSONEncoder().encode([old])
            let rewritten = try JSONEncoder().encode([changed])
            let url = profile.rootDirectory.appendingPathComponent("history.sqlite3")
            try self.makePreAccountingHistoryDatabase(at: url, source: original)
            defaults.set(rewritten, forKey: key)
            let writer = TranscriptionHistoryWriter(defaults: defaults, url: url, profile: profile)
            let rows = try await writer.load()
            XCTAssertTrue(rows.isEmpty)
            let recovery = try await writer.archiveUnreadableLegacyHistory()
            XCTAssertEqual(try Data(contentsOf: recovery.appendingPathComponent("legacy-0.json")), rewritten)
            XCTAssertNil(defaults.data(forKey: key))
            let after = try await writer.load()
            XCTAssertTrue(after.isEmpty)
        }
    }

    func testRejectedSubstitutionCannotBecomePositiveDictionaryOrArchiveEnrollment() async throws {
        try await self.withSyntheticArchiveProfile { profile, coordinator in
            SettingsStore.shared.dictionaryCorrectionArchiveEnabled = true
            var candidate = try self.archiveCandidate(admission: DictionaryCorrectionArchiveAdmission.capture(filePersistenceAllowed: true))
            let entry = SettingsStore.CustomDictionaryEntry(triggers: [candidate.heardText], replacement: candidate.correctedText)
            candidate.negativeCorrection = DictionaryNegativeCorrection(evidence: DictionaryAcousticEvidence(id: UUID(), entryID: entry.id,
                label: candidate.heardText, profileKey: "synthetic", modelKey: "synthetic", sourceWordRange: 0..<1,
                frames: DictionaryMatchFrames(hiddenSize: 1, values: [1])), correctedText: candidate.correctedText,
                expiresAt: Date().addingTimeInterval(60))
            let receipt = DictionaryAudioLearningService.SavedCorrection(id: candidate.id, entry: entry, heardText: candidate.heardText,
                correctedText: candidate.correctedText, profile: profile, createdEntry: true)
            XCTAssertFalse(AutomaticDictionaryCorrectionTracker.archiveCommittedCorrection(candidate, receipt: receipt,
                coordinator: coordinator, archive: { _ in XCTFail("Rejected substitution archived as a positive example") }))
            let session = AutomaticDictionaryTrainingSession(candidate: candidate, asr: AppServices.shared.asr,
                archiveExample: { _ in XCTFail("Negative feedback became positive archival") }, archiveSaves: coordinator)
            session.addOnlyCorrection()
            XCTAssertTrue(SettingsStore.shared.customDictionaryEntries.isEmpty)
            XCTAssertEqual(session.screen, .choice)
            XCTAssertFalse(FileManager.default.fileExists(atPath: profile.rootDirectory.path))
        }
    }
}
