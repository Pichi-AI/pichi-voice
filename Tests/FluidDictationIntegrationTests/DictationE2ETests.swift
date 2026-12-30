// Existing end-to-end fixture suite is kept together to share its setup and helpers.
// swiftlint:disable file_length
import AppKit
import Combine
@testable import FluidVoice_Debug
import Foundation
import SwiftUI
#if arch(arm64)
import FluidAudio
#endif
import XCTest

@MainActor
final class ExternalDictationHistoryCorrectionTests: XCTestCase {
    private func withHistory(removeDictionaryEvidence: (@MainActor (Set<UUID>) async throws -> Void)? = nil,
                             _ body: (TranscriptionHistoryStore, TranscriptionHistoryWriter, URL) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ExternalHistory-\(UUID().uuidString)")
        let suite = "ExternalHistory-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let writer = TranscriptionHistoryWriter(defaults: defaults, url: root.appendingPathComponent("history.sqlite3"))
        let evidence = DictionaryNegativeExampleStore(url: root.appendingPathComponent("history-evidence.plist"), collectionEnabled: { true })
        let history = TranscriptionHistoryStore(writer: writer, audioStore: DictationAudioHistoryStore(rootDirectory: root),
            removeDictionaryEvidence: removeDictionaryEvidence ?? { try await evidence.removeRetainedEvidence(ids: $0) })
        do {
            try await history.waitUntilLoaded()
            try await body(history, writer, root)
        } catch {
            await history.finishPendingWrites()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
            throw error
        }
        await history.finishPendingWrites()
        defaults.removePersistentDomain(forName: suite)
        try FileManager.default.removeItem(at: root)
    }

    func testForwardProvenanceSurvivesGrowingShrinkingAndRepeatedRevisions() throws {
        let original = "Ёжик 🦔 Pech Voice next"
        let range = (original as NSString).range(of: "Pech")
        var map = DictionaryCorrectionTextMap(originalText: original)
        XCTAssertTrue(map.replace(range: range, replacement: "Pichii"))
        let revised = try XCTUnwrap(map.currentRange(forOriginal: range))
        XCTAssertEqual((map.text as NSString).substring(with: revised), "Pichii")
        XCTAssertTrue(map.replace(range: revised, replacement: "Pichi"))
        let final = try XCTUnwrap(map.currentRange(forOriginal: range))
        XCTAssertEqual((map.text as NSString).substring(with: final), "Pichi")
        XCTAssertEqual(map.originalRange(for: final), range)
        XCTAssertNil(map.currentRange(forOriginal: NSRange(location: range.location + 1, length: 1)))
    }

    func testTextAlignmentHandlesFormattingAndRejectsAmbiguousRewrites() {
        let source = "ёжик pech voice сегодня"
        let delivered = "Ёжик, Pech Voice сегодня!"
        XCTAssertEqual(DictionaryLearningAlignmentResolver.textRange(in: source, delivered: delivered,
            selected: (delivered as NSString).range(of: "Pech")), (source as NSString).range(of: "pech"))
        XCTAssertNil(DictionaryLearningAlignmentResolver.textRange(in: "red term blue red term blue", delivered: "red term blue",
            selected: NSRange(location: 4, length: 4)))
        XCTAssertNil(DictionaryLearningAlignmentResolver.textRange(in: source, delivered: delivered,
            selected: NSRange(location: NSNotFound, length: 4)))
    }

    func testExternalDetectorCorrectionUpdatesOnlyLinkedRowAndPersistsHistoryMarkers() async throws {
        try await self.withHistory { history, writer, _ in
            let raw = "Ёжик 🦔 Pech Voice, Pech Voice."
            let id = UUID(), other = UUID()
            history.addEntry(id: id, rawText: raw, processedText: raw, appName: "Fixture", windowTitle: "Fixture")
            history.addEntry(id: other, rawText: raw, processedText: raw, appName: "Fixture", windowTitle: "Fixture")
            let session = try XCTUnwrap(DictationHistoryCorrectionSession(history: history, entryID: id,
                deliveredText: raw, profile: PrivateProfileStorage.current))
            let prefix = "Existing draft: "
            let before = prefix + raw
            let edited = before.replacingOccurrences(of: "Pech", with: "Pichi", options: [], range: before.range(of: "Pech"))
            let candidate = try XCTUnwrap(AutomaticDictionaryCorrectionDetector.candidate(before: before, after: edited,
                insertedRange: NSRange(location: prefix.utf16.count, length: raw.utf16.count)))
            XCTAssertTrue(session.apply(originalDeliveredRange: try XCTUnwrap(candidate.sourceUTF16Range), replacement: candidate.correctedText))
            let entry = try XCTUnwrap(history.entries.first { $0.id == id })
            XCTAssertEqual(entry.rawText, raw)
            XCTAssertEqual(entry.sourceTranscriptText, "Ёжик 🦔 Pichi Voice, Pichi Voice.")
            XCTAssertEqual(entry.processedText, entry.sourceTranscriptText)
            XCTAssertEqual(entry.sourceFragments.count, 2)
            XCTAssertTrue(entry.sourceFragments.allSatisfy { $0.text == "Pichi" && $0.correctionID != nil && $0.originalRange != nil })
            XCTAssertEqual(entry.originalProcessedText, raw)
            XCTAssertNotNil(entry.searchRevision)
            XCTAssertEqual(history.entries.first { $0.id == other }?.processedText, raw)
            await history.finishPendingWrites()
            let saved = try await writer.load()
            XCTAssertEqual(saved.first { $0.id == id }, entry)
        }
    }

    func testRepeatedExternalRevisionsReplaceOneCorrectionAndRestoreOriginalSpelling() async throws {
        try await self.withHistory { history, _, _ in
            let raw = "Pech then Wrod", id = UUID()
            history.addEntry(id: id, rawText: raw, processedText: raw, appName: "Fixture", windowTitle: "Fixture")
            let session = try XCTUnwrap(DictationHistoryCorrectionSession(history: history, entryID: id,
                deliveredText: raw, profile: PrivateProfileStorage.current))
            let first = (raw as NSString).range(of: "Pech"), second = (raw as NSString).range(of: "Wrod")
            XCTAssertTrue(session.apply(originalDeliveredRange: first, replacement: "Pichii"))
            XCTAssertTrue(session.apply(originalDeliveredRange: first, replacement: "Pichi"))
            XCTAssertTrue(session.apply(originalDeliveredRange: second, replacement: "Word"))
            XCTAssertEqual(history.entries[0].sourceTranscriptText, "Pichi then Word")
            XCTAssertEqual(history.entries[0].sourceFragments.count, 2)
            XCTAssertFalse(history.entries[0].sourceFragments.contains { $0.text == "Pichii" })
            XCTAssertTrue(session.apply(originalDeliveredRange: first, replacement: "Pech"))
            XCTAssertEqual(history.entries[0].sourceTranscriptText, "Pech then Word")
        }
    }

    func testSourceCorrectionProjectsThroughFormattingAndAmbiguousAIEditChangesFinalOnly() async throws {
        try await self.withHistory { history, _, _ in
            let id = UUID(), raw = "ёжик pech voice сегодня", final = "Ёжик, Pech Voice сегодня!"
            history.addEntry(id: id, rawText: raw, processedText: final, appName: "Fixture", windowTitle: "Fixture", wasAIProcessed: true)
            let session = try XCTUnwrap(DictationHistoryCorrectionSession(history: history, entryID: id,
                deliveredText: final, profile: PrivateProfileStorage.current))
            XCTAssertTrue(session.apply(originalDeliveredRange: (final as NSString).range(of: "Pech"), replacement: "Pichi"))
            XCTAssertEqual(history.entries[0].sourceTranscriptText, "ёжик Pichi voice сегодня")
            XCTAssertEqual(history.entries[0].processedText, "Ёжик, Pichi Voice сегодня!")
            let rewrittenID = UUID(), rewritten = "Use Wrod now."
            history.addEntry(id: rewrittenID, rawText: "A completely rewritten utterance", processedText: rewritten,
                appName: "Fixture", windowTitle: "Fixture", wasAIProcessed: true)
            let fallback = try XCTUnwrap(DictationHistoryCorrectionSession(history: history, entryID: rewrittenID,
                deliveredText: rewritten, profile: PrivateProfileStorage.current))
            XCTAssertTrue(fallback.apply(originalDeliveredRange: (rewritten as NSString).range(of: "Wrod"), replacement: "Word"))
            XCTAssertEqual(history.entries[0].rawText, "A completely rewritten utterance")
            XCTAssertNil(history.entries[0].correctedRawText)
            XCTAssertEqual(history.entries[0].processedText, "Use Word now.")
        }
    }

    func testStaleHistoryEditAndDeletedEntryCannotBeOverwrittenByExternalField() async throws {
        try await self.withHistory { history, _, _ in
            let id = UUID(), raw = "Pech Voice"
            history.addEntry(id: id, rawText: raw, processedText: raw, appName: "Fixture", windowTitle: "Fixture")
            let session = try XCTUnwrap(DictationHistoryCorrectionSession(history: history, entryID: id,
                deliveredText: raw, profile: PrivateProfileStorage.current))
            XCTAssertTrue(history.applyWordCorrection(entryID: id, expectedText: raw, range: (raw as NSString).range(of: "Voice"),
                replacement: "Audio", profile: PrivateProfileStorage.current, isOriginal: true))
            XCTAssertFalse(session.apply(originalDeliveredRange: (raw as NSString).range(of: "Pech"), replacement: "Pichi"))
            XCTAssertEqual(history.entries[0].sourceTranscriptText, "Pech Audio")
            history.deleteEntry(id: id)
            XCTAssertFalse(session.apply(originalDeliveredRange: (raw as NSString).range(of: "Pech"), replacement: "Pichi"))
            XCTAssertTrue(history.entries.isEmpty)
        }
    }

    func testLateAdmittedAudioAttachmentKeepsExternalCorrection() async throws {
        try await self.withHistory { history, writer, _ in
            let admission = try history.admitRecordingWrite()
            let timestamp = Date()
            let audio = try admission.admitAudioSave(timestamp: timestamp)
            defer { audio.complete() }
            let raw = "Pech Voice"
            history.addEntry(timestamp: timestamp, rawText: raw, processedText: raw,
                appName: "Fixture", windowTitle: "Fixture", admission: admission)
            let session = try XCTUnwrap(DictationHistoryCorrectionSession(history: history, entryID: admission.entryID,
                deliveredText: raw, profile: PrivateProfileStorage.current))
            XCTAssertTrue(session.apply(originalDeliveredRange: (raw as NSString).range(of: "Pech"), replacement: "Pichi"))
            let metadata = try audio.save(snapshot: DictationAudioSnapshot(samples: [Float](repeating: 0.01, count: 160), sampleRate: 16_000, channels: 1), model: "synthetic")
            try admission.attachAudio(metadata, from: audio)
            try await admission.finish()
            await history.finishPendingWrites()
            let saved = try await writer.load()
            let entry = try XCTUnwrap(saved.first)
            XCTAssertEqual(entry.rawText, raw)
            XCTAssertEqual(entry.sourceTranscriptText, "Pichi Voice")
            XCTAssertEqual(entry.processedText, "Pichi Voice")
            XCTAssertEqual(entry.audio, metadata)
            XCTAssertEqual(entry.sourceFragments.first?.text, "Pichi")
            XCTAssertEqual(history.admittedRecordingWriteCount, 0)
        }
    }
}

extension ExternalDictationHistoryCorrectionTests {
    func testExternalObservationAdmitsHistoryAndTextFeedbackWithoutAcousticLearning() {
        XCTAssertTrue(AutomaticDictionaryCorrectionTracker.shouldObserve(automaticLearningEnabled: false, acousticFeedbackEnabled: false,
            textFeedbackEnabled: true, hasHistory: false, hasDictionarySubstitutions: true))
        XCTAssertTrue(AutomaticDictionaryCorrectionTracker.shouldObserve(automaticLearningEnabled: false, acousticFeedbackEnabled: false,
            textFeedbackEnabled: false, hasHistory: true, hasDictionarySubstitutions: false))
        XCTAssertFalse(AutomaticDictionaryCorrectionTracker.shouldObserve(automaticLearningEnabled: false, acousticFeedbackEnabled: false,
            textFeedbackEnabled: false, hasHistory: false, hasDictionarySubstitutions: true))
        XCTAssertFalse(AutomaticDictionaryCorrectionTracker.shouldObserve(automaticLearningEnabled: false, acousticFeedbackEnabled: false,
            textFeedbackEnabled: true, hasHistory: false, hasDictionarySubstitutions: false))
    }

    func testSymbolDistinctTextRejectionRestoresCAndDoesNotVetoCSharpAlias() async throws {
        try await self.withHistory { history, _, root in
            let suite = "SymbolFeedback-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let prefs = PrivateProfileDefaults.shared
            let keys = ["DictionarySharedFeatureMatcherEnabled", "DictionaryNegativeLearningEnabled", "DictionaryNegativeComparisonEnabled"]
            let previous = keys.map { prefs.object(forKey: $0) }, oldEntries = SettingsStore.shared.customDictionaryEntries
            defer {
                for (key, value) in zip(keys, previous) { prefs.set(value, forKey: key) }
                SettingsStore.shared.customDictionaryEntries = oldEntries; ASRService.invalidateDictionaryCache()
            }
            prefs.set(false, forKey: keys[0]); prefs.set(true, forKey: keys[1]); prefs.set(true, forKey: keys[2])
            let entry = SettingsStore.CustomDictionaryEntry(triggers: ["C", "C#"], replacement: "C++")
            SettingsStore.shared.customDictionaryEntries = [entry]; ASRService.invalidateDictionaryCache()
            let textStore = DictionaryTextRejectionStore(defaults: defaults)
            var trace = DictionaryReplacementTrace(text: "C")
            let output = ASRService.applyCustomDictionary("C", onReplacement: { id, range, _, label in
                trace.replace(range: range, entryID: id, label: label, kind: .textRule)
            }, rejections: textStore)
            XCTAssertEqual(output, "C++")
            let hit = try XCTUnwrap(trace.replacements.first), id = UUID()
            XCTAssertNotNil(DictionaryReplacementTrace.rejection(in: [hit], originalRange: hit.range, replacement: "C"))
            history.addEntry(id: id, rawText: output, processedText: output, appName: "Fixture", windowTitle: "Fixture", dictionaryReplacements: [hit])
            let service = DictionaryRejectionService(negatives: DictionaryNegativeExampleStore(url: root.appendingPathComponent("symbols.plist"), collectionEnabled: { true }),
                profiles: { [] }, entries: { [entry] }, textRejections: textStore)
            let result = await service.restore(entryID: id, replacementID: hit.id, expectedSource: output, history: history, profile: PrivateProfileStorage.current)
            XCTAssertTrue(result.restored); XCTAssertTrue(result.negativeSaved)
            XCTAssertEqual(history.entries[0].sourceTranscriptText, "C")
            XCTAssertEqual(ASRService.applyCustomDictionary("C", rejections: textStore), "C")
            XCTAssertEqual(ASRService.applyCustomDictionary("C#", rejections: textStore), "C++")
            XCTAssertEqual(history.entries[0].rejectedDictionaryReplacement(at: NSRange(location: 0, length: 1), replacement: "D")?.id, hit.id,
                "Later versions remain negative feedback for the original substitution")
        }
    }

    func testMigratedPronunciationFeedbackRequiresItsExactSourceAndTarget() throws {
        let (entry, source, alignment) = self.acousticFixture()
        let original = try XCTUnwrap(alignment.acousticEvidence.first)
        let target = "synthetic-coreml"
        let key = GigaAMEncoderDictionaryStorage.feedbackProfileKey(source, modelKey: target)
        func evidence(_ modelKey: String, _ profileKey: String) -> DictionaryAcousticEvidence {
            .init(id: UUID(), entryID: entry.id, label: entry.replacement, profileKey: profileKey,
                  modelKey: modelKey, sourceWordRange: 0..<1, frames: original.frames)
        }
        XCTAssertTrue(DictionaryRejectionService.matchesSourceProfile(evidence(target, key), in: [source]))
        XCTAssertFalse(DictionaryRejectionService.matchesSourceProfile(evidence(target, original.profileKey), in: [source]))
        XCTAssertFalse(DictionaryRejectionService.matchesSourceProfile(evidence("another-target", key), in: [source]))
        XCTAssertFalse(DictionaryRejectionService.matchesSourceProfile(evidence(target, key), in: []))
        XCTAssertTrue(DictionaryRejectionService.matchesSourceProfile(original, in: [source]))
    }

    func testIndependentHistoryRejectionsSurviveCancellationOfEarlierPresentation() async throws {
        try await self.withHistory { history, _, root in
            let (entry, profile, initial) = self.acousticFixture()
            let firstEvidence = try XCTUnwrap(initial.acousticEvidence.first)
            let secondEvidence = DictionaryAcousticEvidence(id: UUID(), entryID: entry.id, label: entry.replacement,
                profileKey: firstEvidence.profileKey, modelKey: profile.modelKey, sourceWordRange: 2..<3, frames: firstEvidence.frames)
            var alignment = DictionaryLearningAlignment(modelKey: profile.modelKey,
                words: [.init(text: "ну", start: 0, end: 0.2), .init(text: "потом", start: 0.3, end: 0.5), .init(text: "ну", start: 0.6, end: 0.8)],
                originalText: "ну потом ну")
            alignment.acousticEvidence = [firstEvidence, secondEvidence]
            let trace = DictionaryReplacementTrace.acoustic(output: "Newo потом Newo", alignment: alignment)
            let hits = trace.replacements.sorted { $0.location < $1.location }
            XCTAssertEqual(hits.count, 2)
            let id = UUID(), gate = DictionaryRejectionTestGate()
            let store = DictionaryNegativeExampleStore(url: root.appendingPathComponent("independent.plist"), collectionEnabled: { true })
            try await store.retainEvidence([firstEvidence, secondEvidence])
            history.addEntry(id: id, rawText: trace.text, processedText: trace.text, appName: "Fixture", windowTitle: "Fixture", dictionaryReplacements: hits)
            let suite = "IndependentFeedback-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            var paused = false
            let service = DictionaryRejectionService(negatives: store, profiles: {
                if !paused { paused = true; await gate.pause() }
                return [profile]
            }, entries: { [entry] }, textRejections: DictionaryTextRejectionStore(defaults: defaults), enabled: { true })
            let firstPresentation = Task { @MainActor in
                let result = await service.restore(entryID: id, replacementID: hits[0].id, expectedSource: trace.text,
                    history: history, profile: PrivateProfileStorage.current)
                gate.finished(); return result
            }
            let reached = await gate.waitForEntry()
            XCTAssertTrue(reached)
            firstPresentation.cancel()
            let second = await service.restore(entryID: id, replacementID: hits[1].id, expectedSource: history.entries[0].sourceTranscriptText,
                history: history, profile: PrivateProfileStorage.current)
            gate.release()
            let first = await firstPresentation.value
            XCTAssertTrue(first.restored); XCTAssertTrue(first.negativeSaved)
            XCTAssertTrue(second.restored); XCTAssertTrue(second.negativeSaved)
            let learned = await store.frames(entryID: entry.id, profileKey: firstEvidence.profileKey, modelKey: profile.modelKey)
            XCTAssertEqual(learned.count, 2)
            XCTAssertEqual(history.entries[0].sourceTranscriptText, "ну потом ну")
            XCTAssertEqual(service.pendingFeedbackCount, 0)
        }
    }

    func testFeedbackQueueBoundsAndJoinsProfileRetirement() async throws {
        try await self.withHistory { _, _, root in
            let suite = "BoundedFeedback-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let entry = SettingsStore.CustomDictionaryEntry(triggers: [], replacement: "Newo")
            let service = DictionaryRejectionService(negatives: DictionaryNegativeExampleStore(url: root.appendingPathComponent("queue.plist"), collectionEnabled: { true }),
                profiles: { [] }, entries: { [entry] }, textRejections: DictionaryTextRejectionStore(defaults: defaults), enabled: { true })
            var jobs: [Task<Bool, Never>] = []
            for _ in 0..<32 {
                let hit = DictionaryHistoryReplacement(id: UUID(), entryID: entry.id, label: entry.replacement, heard: "ну", location: 0, length: 4, kind: .textRule)
                jobs.append(try XCTUnwrap(service.enqueue(hit, corrected: "ну", profile: PrivateProfileStorage.current)))
            }
            let overflow = DictionaryHistoryReplacement(id: UUID(), entryID: entry.id, label: entry.replacement, heard: "ну", location: 0, length: 4, kind: .textRule)
            XCTAssertEqual(service.pendingFeedbackCount, 32)
            XCTAssertNil(service.enqueue(overflow, corrected: "ну", profile: PrivateProfileStorage.current))
            await service.prepareForPrivateProfileTransition()
            XCTAssertEqual(service.pendingFeedbackCount, 0)
            for job in jobs { let saved = await job.value; XCTAssertFalse(saved) }
            XCTAssertNil(service.enqueue(overflow, corrected: "ну", profile: PrivateProfileStorage.current))
        }
    }

    func testNegativeLearningDefaultsOnAndHonorsSavedOffChoices() {
        let prefs = PrivateProfileDefaults.shared
        let keys = ["DictionarySharedFeatureMatcherEnabled", "DictionaryNegativeLearningEnabled", "DictionaryNegativeComparisonEnabled"]
        let previous = keys.map { prefs.object(forKey: $0) }
        defer { for (key, value) in zip(keys, previous) { prefs.set(value, forKey: key) } }
        keys.forEach { prefs.removeObject(forKey: $0) }
        XCTAssertTrue(DictionaryMatcherExperiment.collectNegatives)
        XCTAssertTrue(DictionaryMatcherExperiment.compareNegatives)
        prefs.set(false, forKey: keys[1]); prefs.set(false, forKey: keys[2])
        XCTAssertFalse(DictionaryMatcherExperiment.collectNegatives)
        XCTAssertFalse(DictionaryMatcherExperiment.compareNegatives)
        prefs.removeObject(forKey: keys[1]); prefs.removeObject(forKey: keys[2]); prefs.set(false, forKey: keys[0])
        XCTAssertFalse(DictionaryMatcherExperiment.collectNegatives)
        XCTAssertFalse(DictionaryMatcherExperiment.compareNegatives)
        XCTAssertTrue(DictionaryMatcherExperiment.collectTextNegatives)
        XCTAssertTrue(DictionaryMatcherExperiment.compareTextNegatives)
    }

    func testPersistedProvenanceBoundsEvidenceWithoutLosingRestoreText() {
        let entryID = UUID(), text = "Newo Newo Newo"
        let frames = DictionaryMatchFrames(hiddenSize: 1024, values: [Float](repeating: 0.01, count: 65_536))
        let hits = [0, 5, 10].map { location in
            DictionaryHistoryReplacement(id: UUID(), entryID: entryID, label: "Newo", heard: "ну", location: location, length: 4,
                kind: .acoustic, evidence: DictionaryAcousticEvidence(id: UUID(), entryID: entryID, label: "Newo",
                    profileKey: "synthetic", modelKey: "synthetic", sourceWordRange: 0..<1, frames: frames))
        }
        let sanitized = DictionaryHistoryReplacement.sanitized(hits, in: text)
        XCTAssertEqual(sanitized.count, 3)
        XCTAssertTrue(sanitized.compactMap(\.evidence).isEmpty)
        XCTAssertEqual(sanitized.compactMap(\.evidenceID).count, 3)
        XCTAssertEqual(sanitized.last?.heard, "ну")
    }

    private func acousticFixture() -> (SettingsStore.CustomDictionaryEntry, PronunciationDictionaryProfile, DictionaryLearningAlignment) {
        let entry = SettingsStore.CustomDictionaryEntry(triggers: [], replacement: "Newo")
        let positive = PronunciationEnrollmentCapture(values: [1, 0], sourceFrameCount: 3, modelKey: "parakeet-v2")
        let profile = PronunciationDictionaryProfile(dictionaryEntryID: entry.id, label: entry.replacement,
            modelKey: "parakeet-v2", hiddenSize: 2, enrollments: [positive, positive, positive])
        let frames = DictionaryMatchFrames(hiddenSize: 2, values: [0.6, 0.8, 0.6, 0.8, 0.6, 0.8])
        let evidence = DictionaryAcousticEvidence(id: UUID(), entryID: entry.id, label: entry.replacement,
            profileKey: DictionaryNegativeEvidenceResolver.profileKey(profile) + ":shared-features-v1", modelKey: profile.modelKey,
            sourceWordRange: 0..<1, frames: frames)
        var alignment = DictionaryLearningAlignment(modelKey: profile.modelKey,
            words: [.init(text: "ну", start: 0, end: 0.2), .init(text: "потом", start: 0.3, end: 0.5), .init(text: "Newo", start: 0.6, end: 0.8)],
            originalText: "ну потом Newo")
        alignment.acousticEvidence = [evidence]
        return (entry, profile, alignment)
    }

    func testFormattingAndChainedRulesKeepExactModelOriginAndActualRuleInput() throws {
        let entryID = UUID()
        let evidence = DictionaryAcousticEvidence(id: UUID(), entryID: entryID, label: "C++", profileKey: "synthetic",
            modelKey: "synthetic", sourceWordRange: 1..<4, frames: .init(hiddenSize: 2, values: [1, 0]))
        var alignment = DictionaryLearningAlignment(modelKey: "synthetic", words: [
            .init(text: "изучаем", start: 0, end: 0.1), .init(text: "си", start: 0.2, end: 0.3),
            .init(text: "плюс", start: 0.4, end: 0.5), .init(text: "плюс", start: 0.6, end: 0.7), .init(text: "сегодня", start: 0.8, end: 0.9),
        ], originalText: "изучаем си плюс плюс сегодня")
        alignment.acousticEvidence = [evidence]
        var trace = DictionaryReplacementTrace.acoustic(output: "изучаем C++ сегодня", alignment: alignment)
        trace.remap(to: "Изучаем C++ сегодня!")
        XCTAssertEqual(trace.replacements.first?.heard, "си плюс плюс")
        XCTAssertEqual(DictionaryLearningAlignmentResolver.textRange(in: "Изучаем C++ сегодня!", delivered: "изучаем C++ сегодня",
            selected: NSRange(location: 8, length: 3)), NSRange(location: 8, length: 3))
        trace.replace(range: (trace.text as NSString).range(of: "C++ сегодня"), entryID: UUID(), label: "CompilerToday", kind: .textRule)
        let chained = try XCTUnwrap(trace.replacements.first)
        XCTAssertEqual(chained.heard, "си плюс плюс сегодня")
        XCTAssertEqual(chained.ruleInput, "C++ сегодня")
        XCTAssertEqual(trace.text, "Изучаем CompilerToday!")
    }

    func testTraceStillTracksActualTextAfterAnUnpublishableReplacement() {
        var trace = DictionaryReplacementTrace(text: "a b")
        let long = String(repeating: "x", count: 321)
        trace.replace(range: NSRange(location: 0, length: 1), entryID: UUID(), label: long, kind: .textRule)
        XCTAssertTrue(trace.replacements.isEmpty)
        trace.replace(range: NSRange(location: 322, length: 1), entryID: UUID(), label: "Beta", kind: .textRule)
        XCTAssertEqual(trace.text, long + " Beta")
        XCTAssertEqual(trace.replacements.first?.heard, "b")
        XCTAssertEqual(trace.replacements.first?.location, 322)
    }

    func testCorrectingLiteralRepeatPreservesDistinctDictionaryOccurrenceAndMarker() async throws {
        try await self.withHistory { history, _, _ in
            let (_, _, alignment) = self.acousticFixture()
            let trace = DictionaryReplacementTrace.acoustic(output: "Newo потом Newo", alignment: alignment)
            let id = UUID(), hit = try XCTUnwrap(trace.replacements.first)
            history.addEntry(id: id, rawText: trace.text, processedText: trace.text, appName: "Fixture", windowTitle: "Fixture", dictionaryReplacements: trace.replacements)
            let session = try XCTUnwrap(DictationHistoryCorrectionSession(history: history, entryID: id,
                deliveredText: trace.text, profile: PrivateProfileStorage.current))
            let selected = (trace.text as NSString).range(of: "Newo", options: .backwards)
            XCTAssertTrue(session.apply(originalDeliveredRange: selected, replacement: "Neo"))
            XCTAssertEqual(history.entries[0].sourceTranscriptText, "Newo потом Neo")
            XCTAssertEqual(history.entries[0].processedText, "Newo потом Neo")
            XCTAssertEqual(history.entries[0].currentDictionaryReplacements.first?.id, hit.id)
            let plan = try XCTUnwrap(DictionaryCorrectionReplacementPlan(sourceText: trace.text, range: selected,
                replacement: "Neo", protectedRanges: [hit.range]))
            XCTAssertEqual(plan.text, "Newo потом Neo")
            XCTAssertTrue(session.apply(originalDeliveredRange: (trace.text as NSString).range(of: "потом"), replacement: "затем"))
            XCTAssertEqual(history.entries[0].sourceTranscriptText, "Newo затем Neo")
        }
    }

    func testBoundedEvidenceArchiveEvictsOldReferencesAndClearRemovesArchive() async throws {
        try await self.withHistory { _, _, root in
            let (_, _, alignment) = self.acousticFixture()
            let reference = try XCTUnwrap(alignment.acousticEvidence.first)
            let evidence = (0..<33).map { _ in
                DictionaryAcousticEvidence(id: UUID(), entryID: reference.entryID, label: reference.label, profileKey: reference.profileKey,
                    modelKey: reference.modelKey, sourceWordRange: reference.sourceWordRange, frames: reference.frames)
            }
            let store = DictionaryNegativeExampleStore(url: root.appendingPathComponent("bounded.plist"), collectionEnabled: { true })
            try await store.retainEvidence(evidence)
            let first = await store.retainedEvidence(id: evidence[0].id), last = await store.retainedEvidence(id: evidence[32].id)
            XCTAssertNil(first); XCTAssertEqual(last, evidence[32])
            try await store.clear()
            let cleared = await store.retainedEvidence(id: evidence[32].id)
            XCTAssertNil(cleared)
        }
    }

    func testSubsequentUnrelatedCorrectionCannotInvalidateAdmittedNegative() async throws {
        try await self.withHistory { history, _, root in
            let (entry, profile, alignment) = self.acousticFixture()
            let trace = DictionaryReplacementTrace.acoustic(output: "Newo потом Newo", alignment: alignment)
            let id = UUID(), hit = try XCTUnwrap(trace.replacements.first)
            history.addEntry(id: id, rawText: trace.text, processedText: trace.text, appName: "Fixture", windowTitle: "Fixture", dictionaryReplacements: trace.replacements)
            XCTAssertTrue(history.applyWordCorrection(entryID: id, expectedText: trace.text, range: hit.range,
                replacement: "ну", profile: PrivateProfileStorage.current, isOriginal: true, replacesAllOccurrences: false))
            let suite = "NegativeRace-\(UUID().uuidString)", gate = DictionaryRejectionTestGate()
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let store = DictionaryNegativeExampleStore(url: root.appendingPathComponent("race.plist"), collectionEnabled: { true })
            var paused = false
            let service = DictionaryRejectionService(negatives: store, profiles: {
                if !paused { paused = true; await gate.pause() }
                return [profile]
            }, entries: { [entry] }, textRejections: DictionaryTextRejectionStore(defaults: defaults), enabled: { true })
            let pending = Task { @MainActor in
                let result = await service.remember(hit, corrected: "ну", profile: PrivateProfileStorage.current,
                    isValid: { history.entries.first?.rejectionRemainsValid(hit.id) == true })
                gate.finished(); return result
            }
            let reached = await gate.waitForEntry()
            XCTAssertTrue(reached)
            let before = history.entries[0].sourceTranscriptText
            XCTAssertTrue(history.applyWordCorrection(entryID: id, expectedText: before, range: (before as NSString).range(of: "потом"),
                replacement: "затем", profile: PrivateProfileStorage.current, isOriginal: true))
            gate.release()
            let saved = await pending.value
            XCTAssertTrue(saved)
            XCTAssertEqual(history.entries[0].sourceTranscriptText, "ну затем Newo")
        }
    }

    func testExternalRejectionMetadataIsIndependentFromHistoryAdmission() {
        let (_, _, alignment) = self.acousticFixture()
        let trace = DictionaryReplacementTrace.acoustic(output: "Newo потом Newo", alignment: alignment)
        let candidate = AutomaticDictionaryCorrectionDetector.candidate(before: trace.text, after: "ну потом Newo",
            insertedRange: NSRange(location: 0, length: trace.text.utf16.count))
        XCTAssertNotNil(candidate)
        let rejected = DictionaryReplacementTrace.rejection(in: trace.replacements,
            originalRange: candidate?.sourceUTF16Range ?? NSRange(location: NSNotFound, length: 0), replacement: candidate?.correctedText ?? "")
        XCTAssertEqual(rejected?.id, trace.replacements.first?.id)
    }

    func testDeletingHistoryRemovesPendingEvidenceAndPreservesSavedNegativeKnowledge() async throws {
        try await self.withHistory { history, _, root in
            let (entry, profile, alignment) = self.acousticFixture()
            let trace = DictionaryReplacementTrace.acoustic(output: "Newo потом Newo", alignment: alignment)
            let evidence = try XCTUnwrap(trace.replacements.first?.evidence)
            let store = DictionaryNegativeExampleStore(url: root.appendingPathComponent("history-evidence.plist"), collectionEnabled: { true })
            try await store.retainEvidence([evidence])
            let revision = await store.revision()
            try await store.save(DictionaryNegativeCorrection(evidence: evidence, correctedText: "ну", expiresAt: Date().addingTimeInterval(120)), expectedRevision: revision)
            let id = UUID()
            history.addEntry(id: id, rawText: trace.text, processedText: trace.text, appName: "Fixture", windowTitle: "Fixture", dictionaryReplacements: trace.replacements)
            history.deleteEntry(id: id)
            await history.finishPendingWrites()
            let pending = await store.retainedEvidence(id: evidence.id)
            let learned = await store.frames(entryID: entry.id, profileKey: evidence.profileKey, modelKey: profile.modelKey)
            XCTAssertNil(pending)
            XCTAssertEqual(learned.count, 1)
        }
    }

    func testCaptureEvidenceFollowsAudioHistoryAdmissionAndRevocation() async throws {
        try await self.withHistory { history, _, root in
            let prefs = PrivateProfileDefaults.shared
            let keys = ["DictionarySharedFeatureMatcherEnabled", "DictionaryNegativeLearningEnabled"]
            let prior = keys.map { prefs.object(forKey: $0) }
            defer { for (key, value) in zip(keys, prior) { prefs.set(value, forKey: key) } }
            keys.forEach { prefs.set(true, forKey: $0) }
            let (_, _, alignment) = self.acousticFixture()
            let trace = DictionaryReplacementTrace.acoustic(output: "Newo потом Newo", alignment: alignment)
            let evidence = try XCTUnwrap(trace.replacements.first?.evidence)
            let store = DictionaryNegativeExampleStore(url: root.appendingPathComponent("history-evidence.plist"), collectionEnabled: { true })
            for mode in ["allowed", "revoked", "audio-off"] {
                let output = try PrivateDictationCaptureOutput(id: UUID(), savesHistory: true, savesAudio: mode != "audio-off",
                    transcriptionModel: "synthetic", history: history, dictionaryEvidence: store)
                let admission = try XCTUnwrap(output.admission)
                history.addEntry(rawText: trace.text, processedText: trace.text, appName: "Fixture", windowTitle: "Fixture",
                    admission: admission, dictionaryReplacements: trace.replacements)
                if mode == "revoked" { history.clearAllHistory() }
                output.saveDictionaryEvidence(trace.replacements)
                let finished = await output.finish()
                XCTAssertTrue(finished)
                let retained = await store.retainedEvidence(id: evidence.id)
                XCTAssertEqual(retained != nil, mode == "allowed")
                history.clearAllHistory()
                await history.finishPendingWrites()
            }
        }
    }

    func testEvidenceCleanupFailureRemainsVisibleAndCanRetry() async throws {
        var attempts = 0
        try await self.withHistory(removeDictionaryEvidence: { _ in
            attempts += 1
            if attempts == 1 { throw NSError(domain: "SyntheticDictionaryEvidenceCleanup", code: 1) }
        }) { history, _, _ in
            let (_, _, alignment) = self.acousticFixture()
            let trace = DictionaryReplacementTrace.acoustic(output: "Newo потом Newo", alignment: alignment)
            let id = UUID()
            history.addEntry(id: id, rawText: trace.text, processedText: trace.text, appName: "Fixture", windowTitle: "Fixture", dictionaryReplacements: trace.replacements)
            history.deleteEntry(id: id)
            await history.finishPendingWrites()
            XCTAssertNotNil(history.persistenceError)
            await history.finishPendingWrites()
            XCTAssertNil(history.persistenceError)
            XCTAssertEqual(attempts, 2)
        }
    }

    func testAcousticTraceMarksOnlyActualReplacementAndPreservesModelSpelling() throws {
        let (_, _, alignment) = self.acousticFixture()
        var trace = DictionaryReplacementTrace.acoustic(output: "Newo потом Newo", alignment: alignment)
        let hit = try XCTUnwrap(trace.replacements.first)
        XCTAssertEqual(trace.replacements.count, 1, "An already spoken canonical word has no replacement origin")
        XCTAssertEqual(hit.heard, "ну")
        XCTAssertEqual(hit.range, NSRange(location: 0, length: 4))
        XCTAssertEqual(hit.kind, .acoustic)
        XCTAssertEqual(hit.evidence?.id, alignment.acousticEvidence.first?.id)
        trace.remap(to: "Newo, потом Newo!")
        XCTAssertEqual(trace.replacements.first?.id, hit.id)
        XCTAssertEqual(trace.replacements.first?.heard, "ну")
        let ambiguous = DictionaryReplacementTrace.acoustic(output: "Unattributed rewritten result", alignment: alignment)
        XCTAssertTrue(ambiguous.replacements.isEmpty)
    }

    func testReplacementTraceAndHistoryRoundTripSurviveManualEditsAndAudio() throws {
        let (_, _, alignment) = self.acousticFixture()
        let trace = DictionaryReplacementTrace.acoustic(output: "Newo потом Newo", alignment: alignment)
        let original = TranscriptionHistoryEntry(rawText: trace.text, processedText: trace.text,
            appName: "Fixture", windowTitle: "Fixture", wasAIProcessed: false, dictionaryReplacements: trace.replacements)
        let metadata = DictationAudioMetadata(fileName: "synthetic.wav", durationMilliseconds: 100, byteCount: 100,
            sampleRate: 16_000, channels: 1, model: "synthetic")
        let updated = original.replacingAudio(metadata).replacingFinalText("Newo, потом Newo!")
        let decoded = try JSONDecoder().decode(TranscriptionHistoryEntry.self, from: JSONEncoder().encode(updated))
        XCTAssertEqual(decoded.dictionaryReplacements, DictionaryHistoryReplacement.sanitized(trace.replacements, in: trace.text))
        XCTAssertTrue(decoded.dictionaryReplacements.compactMap(\.evidence).isEmpty)
        XCTAssertEqual(decoded.currentDictionaryReplacements.count, 1)
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(updated)) as? [String: Any])
        legacy.removeValue(forKey: "dictionaryReplacements")
        let old = try JSONDecoder().decode(TranscriptionHistoryEntry.self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertTrue(old.dictionaryReplacements.isEmpty)
    }

    func testRestoreUsesRecordedModelTextForOneOccurrenceAndPersistsNegativeVeto() async throws {
        try await self.withHistory { history, writer, root in
            let (entry, profile, alignment) = self.acousticFixture()
            let trace = DictionaryReplacementTrace.acoustic(output: "Newo потом Newo", alignment: alignment)
            let suite = "DictionaryReject-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let negatives = DictionaryNegativeExampleStore(url: root.appendingPathComponent("negatives.plist"), collectionEnabled: { true })
            try await negatives.retainEvidence(trace.replacements.compactMap(\.evidence))
            let service = DictionaryRejectionService(negatives: negatives, profiles: { [profile] }, entries: { [entry] },
                textRejections: DictionaryTextRejectionStore(defaults: defaults), enabled: { true })
            let id = UUID(), hit = try XCTUnwrap(trace.replacements.first)
            history.addEntry(id: id, rawText: trace.text, processedText: trace.text, appName: "Fixture", windowTitle: "Fixture",
                dictionaryReplacements: trace.replacements)
            let result = await service.restore(entryID: id, replacementID: hit.id, expectedSource: trace.text,
                history: history, profile: PrivateProfileStorage.current)
            XCTAssertTrue(result.restored)
            XCTAssertTrue(result.negativeSaved)
            XCTAssertEqual(history.entries[0].sourceTranscriptText, "ну потом Newo")
            XCTAssertEqual(history.entries[0].processedText, "ну потом Newo")
            XCTAssertTrue(history.entries[0].currentDictionaryReplacements.isEmpty)
            XCTAssertEqual(history.entries[0].rawText, "Newo потом Newo")
            await history.finishPendingWrites()
            let persisted = try await writer.load()
            XCTAssertEqual(persisted.first, history.entries.first)
            let reloaded = DictionaryNegativeExampleStore(url: root.appendingPathComponent("negatives.plist"), collectionEnabled: { true })
            let evidence = try XCTUnwrap(hit.evidence)
            let frames = await reloaded.frames(entryID: entry.id, profileKey: evidence.profileKey, modelKey: profile.modelKey)
            XCTAssertEqual(frames.count, 1)
            let positive = DictionaryMatchFrames(hiddenSize: 2, values: [1, 0, 1, 0, 1, 0])
            XCTAssertFalse(DictionaryExperimentalMatcher.negativeAllows(query: evidence.frames, references: [positive], negatives: frames))
            XCTAssertTrue(DictionaryExperimentalMatcher.negativeAllows(query: positive, references: [positive], negatives: frames))
            let again = await service.restore(entryID: id, replacementID: hit.id, expectedSource: trace.text,
                history: history, profile: PrivateProfileStorage.current)
            XCTAssertFalse(again.restored, "A stale action cannot restore or learn twice")
        }
    }

    func testChangedPronunciationProfileAndMissingEvidenceDoNotInventNegativeExamples() async throws {
        try await self.withHistory { history, _, root in
            let (entry, profile, alignment) = self.acousticFixture()
            let trace = DictionaryReplacementTrace.acoustic(output: "Newo потом Newo", alignment: alignment)
            let suite = "DictionaryReject-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let negatives = DictionaryNegativeExampleStore(url: root.appendingPathComponent("negatives.plist"), collectionEnabled: { true })
            var changed = profile; changed.label = "Renamed"
            let service = DictionaryRejectionService(negatives: negatives, profiles: { [changed] }, entries: { [entry] },
                textRejections: DictionaryTextRejectionStore(defaults: defaults), enabled: { true })
            let hit = try XCTUnwrap(trace.replacements.first)
            let saved = await service.remember(hit, corrected: "ну", profile: PrivateProfileStorage.current)
            XCTAssertFalse(saved)
            let frames = await negatives.frames(entryID: entry.id, profileKey: try XCTUnwrap(hit.evidence).profileKey, modelKey: profile.modelKey)
            XCTAssertTrue(frames.isEmpty)
            var withoutEvidence = hit; withoutEvidence.evidence = nil
            let id = UUID()
            history.addEntry(id: id, rawText: trace.text, processedText: trace.text, appName: "Fixture", windowTitle: "Fixture",
                dictionaryReplacements: [withoutEvidence])
            let result = await service.restore(entryID: id, replacementID: hit.id, expectedSource: trace.text,
                history: history, profile: PrivateProfileStorage.current)
            XCTAssertTrue(result.restored)
            XCTAssertFalse(result.negativeSaved)
        }
    }

    func testTextRuleRejectionSurvivesRelaunchAndVetoesOnlyRejectedSpelling() async throws {
        try await self.withHistory { history, _, root in
            let suite = "DictionaryTextReject-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let prefs = PrivateProfileDefaults.shared
            let keys = ["DictionarySharedFeatureMatcherEnabled", "DictionaryNegativeComparisonEnabled"]
            let prior = keys.map { prefs.object(forKey: $0) }
            let oldEntries = SettingsStore.shared.customDictionaryEntries
            defer {
                for (key, value) in zip(keys, prior) { prefs.set(value, forKey: key) }
                SettingsStore.shared.customDictionaryEntries = oldEntries; ASRService.invalidateDictionaryCache()
            }
            keys.forEach { prefs.set(true, forKey: $0) }
            let entry = SettingsStore.CustomDictionaryEntry(triggers: ["nuufixture", "newfixture"], replacement: "NewoFixture")
            SettingsStore.shared.customDictionaryEntries = [entry]; ASRService.invalidateDictionaryCache()
            let store = DictionaryTextRejectionStore(defaults: defaults)
            let before = "nuufixture потом newfixture"
            var trace = DictionaryReplacementTrace(text: before)
            let output = ASRService.applyCustomDictionary(before, onReplacement: { id, range, _, replacement in
                trace.replace(range: range, entryID: id, label: replacement, kind: .textRule)
            }, rejections: store)
            XCTAssertEqual(trace.text, output)
            XCTAssertEqual(trace.replacements.count, 2)
            let hit = try XCTUnwrap(trace.replacements.first { $0.heard == "nuufixture" })
            let id = UUID()
            history.addEntry(id: id, rawText: output, processedText: output, appName: "Fixture", windowTitle: "Fixture",
                dictionaryReplacements: trace.replacements)
            let service = DictionaryRejectionService(negatives: DictionaryNegativeExampleStore(url: root.appendingPathComponent("negatives.plist"), collectionEnabled: { true }),
                profiles: { [] }, entries: { [entry] }, textRejections: store, enabled: { true })
            let result = await service.restore(entryID: id, replacementID: hit.id, expectedSource: output,
                history: history, profile: PrivateProfileStorage.current)
            XCTAssertTrue(result.restored); XCTAssertTrue(result.negativeSaved)
            XCTAssertEqual(history.entries[0].sourceTranscriptText, "nuufixture потом NewoFixture")
            let reloaded = DictionaryTextRejectionStore(defaults: defaults)
            XCTAssertEqual(ASRService.applyCustomDictionary(before, rejections: reloaded), "nuufixture потом NewoFixture")
            XCTAssertEqual(SettingsStore.shared.customDictionaryEntries, [entry], "Negative feedback leaves the word and good explicit spelling intact")

            let first = SettingsStore.CustomDictionaryEntry(triggers: ["rawchainlongfixture"], replacement: "StageX")
            let second = SettingsStore.CustomDictionaryEntry(triggers: ["StageX"], replacement: "FinalFixture")
            SettingsStore.shared.customDictionaryEntries = [first, second]; ASRService.invalidateDictionaryCache()
            var chain = DictionaryReplacementTrace(text: "rawchainlongfixture")
            let chainedOutput = ASRService.applyCustomDictionary(chain.text, onReplacement: { id, range, _, replacement in
                chain.replace(range: range, entryID: id, label: replacement, kind: .textRule)
            }, rejections: reloaded)
            XCTAssertEqual(chainedOutput, "FinalFixture")
            let chainedHit = try XCTUnwrap(chain.replacements.first)
            XCTAssertEqual(chainedHit.heard, "rawchainlongfixture")
            XCTAssertEqual(chainedHit.ruleInput, "StageX")
            let chainedService = DictionaryRejectionService(negatives: DictionaryNegativeExampleStore(url: root.appendingPathComponent("chain.plist"), collectionEnabled: { true }),
                profiles: { [] }, entries: { [first, second] }, textRejections: reloaded, enabled: { true })
            let saved = await chainedService.remember(chainedHit, corrected: chainedHit.heard, profile: PrivateProfileStorage.current)
            XCTAssertTrue(saved)
            prefs.set(false, forKey: "DictionarySharedFeatureMatcherEnabled")
            XCTAssertEqual(ASRService.applyCustomDictionary("rawchainlongfixture", rejections: reloaded), "StageX",
                "Text feedback remains active when acoustic pronunciation matching is off")
        }
    }

    func testHistoryNativeEditorShowsDictionaryOriginAndSavesNegativeWithoutPositiveEnrollment() async throws {
        try await self.withHistory { history, _, root in
            let suite = "HistoryNativeReject-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let entry = SettingsStore.CustomDictionaryEntry(triggers: ["nuufixture"], replacement: "NewoFixture")
            let text = "NewoFixture, then NewoFixture."
            let hit = DictionaryHistoryReplacement(id: UUID(), entryID: entry.id, label: entry.replacement, heard: "nuufixture",
                location: 0, length: entry.replacement.utf16.count, kind: .textRule)
            let id = UUID()
            history.addEntry(id: id, rawText: text, processedText: text, appName: "Fixture", windowTitle: "Fixture", dictionaryReplacements: [hit])
            let textRejections = DictionaryTextRejectionStore(defaults: defaults)
            let service = DictionaryRejectionService(negatives: DictionaryNegativeExampleStore(url: root.appendingPathComponent("negative.plist"), collectionEnabled: { true }),
                profiles: { [] }, entries: { [entry] }, textRejections: textRejections, enabled: { true })
            let priorEntries = SettingsStore.shared.customDictionaryEntries
            let original = try XCTUnwrap(history.entries.first)
            let controller = NSHostingController(rootView: HistoryTextComparisonView(entry: original, copy: { _ in true }, historyStore: history, rejectionService: service).appTheme(.dark))
            let window = NSWindow(contentViewController: controller)
            window.isReleasedWhenClosed = false
            window.setContentSize(NSSize(width: 800, height: 640))
            defer { window.contentView = nil; window.close() }
            controller.view.layoutSubtreeIfNeeded()
            func textViews(_ view: NSView) -> [DictionarySelectableTextView] {
                (view as? DictionarySelectableTextView).map { [$0] } ?? view.subviews.flatMap(textViews)
            }
            let views = textViews(controller.view)
            XCTAssertEqual(views.count, 2)
            for view in views {
                XCTAssertNotNil(view.attributedString().attribute(.toolTip, at: 0, effectiveRange: nil))
                XCTAssertNil(view.attributedString().attribute(.toolTip, at: text.utf16.count - entry.replacement.utf16.count - 1, effectiveRange: nil))
            }
            let source = try XCTUnwrap(views.last)
            XCTAssertTrue(source.beginInlineEdit(range: hit.range))
            source.inlineEditor?.stringValue = "nuufixture"
            XCTAssertTrue(source.commitInlineEdit())
            XCTAssertEqual(history.entries[0].sourceTranscriptText, "nuufixture, then NewoFixture.")
            let deadline = ContinuousClock.now.advanced(by: .seconds(2))
            while !textRejections.rejects(entryID: entry.id, label: entry.replacement, heard: hit.heard), ContinuousClock.now < deadline { await Task.yield() }
            XCTAssertTrue(textRejections.rejects(entryID: entry.id, label: entry.replacement, heard: hit.heard))
            XCTAssertEqual(SettingsStore.shared.customDictionaryEntries, priorEntries, "Rejecting an inserted word cannot enroll ordinary replacement speech as a new positive")
        }
    }

    func testNativeDictionaryHistoryAcceptanceWindow() async throws {
        guard let directory = ProcessInfo.processInfo.environment["PICHI_CORRECTION_NATIVE_EVIDENCE_DIR"] else {
            throw XCTSkip("Interactive native evidence is a separate opt-in check")
        }
        try await self.withHistory { history, _, root in
            let (entry, profile, alignment) = self.acousticFixture()
            var trace = DictionaryReplacementTrace.acoustic(output: "Newo потом Newo", alignment: alignment)
            let text = "Newo потом Newo. Pech Voice."
            trace.remap(to: text)
            let id = UUID()
            history.addEntry(id: id, rawText: text, processedText: text, appName: "Synthetic editor", windowTitle: "Synthetic acceptance",
                dictionaryReplacements: trace.replacements)
            XCTAssertTrue(history.applyWordCorrection(entryID: id, expectedText: text, range: (text as NSString).range(of: "Pech"),
                replacement: "Pichi", profile: PrivateProfileStorage.current, isOriginal: true))
            let suite = "NativeHistoryAcceptance-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let negatives = DictionaryNegativeExampleStore(url: root.appendingPathComponent("negative.plist"), collectionEnabled: { true })
            try await negatives.retainEvidence(trace.replacements.compactMap(\.evidence))
            let service = DictionaryRejectionService(negatives: negatives,
                profiles: { [profile] }, entries: { [entry] }, textRejections: DictionaryTextRejectionStore(defaults: defaults), enabled: { true })
            let dark = ProcessInfo.processInfo.environment["PICHI_CORRECTION_NATIVE_THEME"] != "light"
            let theme = AppTheme.adaptive(accent: Color(hex: dark ? AppBrand.profile.accentDark : AppBrand.profile.accentLight) ?? .purple, colorScheme: dark ? .dark : .light)
            let controller = NSHostingController(rootView: NativeDictionaryHistoryFixture(history: history, service: service, entryID: id)
                .appTheme(theme).environment(\.locale, AppLocalization.locale).environment(\.colorScheme, dark ? .dark : .light))
            let window = NSWindow(contentViewController: controller)
            window.title = "Pichi Voice - dictionary correction acceptance"
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.setContentSize(NSSize(width: 880, height: 760))
            window.center(); window.makeKeyAndOrderFront(nil)
            defer { window.contentView = nil; window.close() }
            let output = URL(fileURLWithPath: directory, isDirectory: true)
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            try Data("ready".utf8).write(to: output.appendingPathComponent("ready"))
            let deadline = ContinuousClock.now.advanced(by: .seconds(180))
            while !FileManager.default.fileExists(atPath: output.appendingPathComponent("finish").path), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(100))
            }
            XCTAssertTrue(FileManager.default.fileExists(atPath: output.appendingPathComponent("finish").path), "Native evidence owner must finish the bounded case")
            if ProcessInfo.processInfo.environment["PICHI_CORRECTION_NATIVE_EXPECT_RESTORE"] == "1" {
                XCTAssertEqual(history.entries.first?.sourceTranscriptText, "ну потом Newo. Pichi Voice.")
            }
        }
    }
}

private struct NativeDictionaryHistoryFixture: View {
    @ObservedObject var history: TranscriptionHistoryStore
    let service: DictionaryRejectionService
    let entryID: UUID
    @Environment(\.theme) private var theme
    var body: some View {
        ScrollView {
            if let entry = self.history.entries.first(where: { $0.id == self.entryID }) {
                HistoryTextComparisonView(entry: entry, copy: { _ in true }, historyStore: self.history, rejectionService: self.service)
                    .padding(24)
            }
        }.background(self.theme.palette.contentBackground)
    }
}

@MainActor
private final class DictionaryRejectionTestGate {
    private var entered = false
    private var complete = false
    private var opened = false
    private var entryWaiter: CheckedContinuation<Bool, Never>?
    private var paused: CheckedContinuation<Void, Never>?
    func pause() async {
        self.entered = true; self.entryWaiter?.resume(returning: true); self.entryWaiter = nil
        if self.opened { return }
        await withCheckedContinuation { self.paused = $0 }
    }
    func waitForEntry() async -> Bool {
        if self.entered { return true }
        if self.complete { return false }
        return await withCheckedContinuation { self.entryWaiter = $0 }
    }
    func release() { self.opened = true; self.paused?.resume(); self.paused = nil }
    func finished() { self.complete = true; self.entryWaiter?.resume(returning: self.entered); self.entryWaiter = nil }
}

@MainActor
final class DictationE2ETests: XCTestCase {
    // Pronunciation features are opt-in in the app; these tests exercise the enabled paths.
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

    private let enableTranscriptionSoundsKey = "EnableTranscriptionSounds"
    private let transcriptionStartSoundKey = "TranscriptionStartSound"
    private let dictationPromptProfilesKey = "DictationPromptProfiles"
    private let appPromptBindingsKey = "AppPromptBindings"
    private let selectedDictationPromptIDKey = "SelectedDictationPromptID"
    private let selectedEditPromptIDKey = "SelectedEditPromptID"
    private let dictationPromptOffKey = "DictationPromptOff"
    private let editPromptOffKey = "EditPromptOff"
    private let defaultDictationPromptOverrideKey = "DefaultDictationPromptOverride"
    private let defaultEditPromptOverrideKey = "DefaultEditPromptOverride"
    private let dictationPromptRoutingScopeKey = "DictationPromptRoutingScope"
    private let savedProvidersKey = "SavedProviders"
    private let selectedProviderIDKey = "SelectedProviderID"
    private let selectedAIModelKey = "SelectedAIModel"
    private let availableModelsByProviderKey = "AvailableModelsByProvider"
    private let selectedModelByProviderKey = "SelectedModelByProvider"
    private let dictationPromptConfigurationsKey = "DictationPromptConfigurations"
    private let customDictionaryEntriesKey = "CustomDictionaryEntries"
    private let autoConvertPunctuationEnabledKey = "AutoConvertPunctuationEnabled"
    private let literalDictationFormattingEnabledKey = "LiteralDictationFormattingEnabled"
    private let punctuationDictionaryPrefixKey = "PunctuationDictionaryPrefix"
    private let punctuationDictionaryRulesKey = "PunctuationDictionaryRules"
    private let spokenFormattingActionRulesKey = "SpokenFormattingActionRules"
    private let commandModeLinkedToGlobalKey = "CommandModeLinkedToGlobal"
    private let commandModeSelectedProviderIDKey = "CommandModeSelectedProviderID"
    private let commandModeSelectedModelKey = "CommandModeSelectedModel"
    private let rewriteModeLinkedToGlobalKey = "RewriteModeLinkedToGlobal"
    private let rewriteModeSelectedProviderIDKey = "RewriteModeSelectedProviderID"
    private let rewriteModeSelectedModelKey = "RewriteModeSelectedModel"
    private var privateAISelectedModelIDKey: String {
        PrivateAIProviderFeature.shared.selectedModelDefaultsKey
    }

    private var privateAILocalModelPathKey: String {
        PrivateAIProviderFeature.shared.localModelPathDefaultsKey
    }

    private var privateAIPrefixKVCacheEnabledKey: String {
        PrivateAIProviderFeature.shared.prefixCacheDefaultsKey
    }

    private var privateAIBoostEnabledKey: String {
        PrivateAIProviderFeature.shared.boostDefaultsKey
    }

    private let privateAIContextTokenLimitKey = "PrivateAIProviderContextTokenLimit"
    private let privateAIContextDefaultMigratedTo4KKey = "PrivateAIProviderContextDefaultMigratedTo4K"

    private let verifiedProviderFingerprintsKey = "VerifiedProviderFingerprints"
    private let verifiedPrivateAIModelFingerprintsKey = "VerifiedPrivateAIModelFingerprints"

    private var punctuationFormattingDefaultsKeys: [String] {
        [
            self.autoConvertPunctuationEnabledKey,
            self.punctuationDictionaryPrefixKey,
            self.punctuationDictionaryRulesKey,
            self.spokenFormattingActionRulesKey,
        ]
    }

    func testTranscriptionHistoryEntryClipboardTextPrefersProcessedText() {
        let entry = TranscriptionHistoryEntry(
            rawText: " raw transcript ",
            processedText: " processed transcript ",
            appName: "Notes",
            windowTitle: "Draft",
            wasAIProcessed: true
        )

        XCTAssertEqual(entry.clipboardText, "processed transcript")
    }

    func testTranscriptionHistoryEntryClipboardTextFallsBackToRawText() {
        let entry = TranscriptionHistoryEntry(
            rawText: " raw transcript ",
            processedText: "   ",
            appName: "Notes",
            windowTitle: "Draft",
            wasAIProcessed: false
        )

        XCTAssertEqual(entry.clipboardText, "raw transcript")
    }

    func testTranscriptionHistoryEntryClipboardTextSkipsEmptyText() {
        let entry = TranscriptionHistoryEntry(
            rawText: "   ",
            processedText: "   ",
            appName: "Notes",
            windowTitle: "Draft",
            wasAIProcessed: false
        )

        XCTAssertNil(entry.clipboardText)
    }

    func testTranscriptionHistoryEntryRoundTripPreservesProcessingTimes() throws {
        let entry = TranscriptionHistoryEntry(
            rawText: "raw",
            processedText: "clean",
            appName: "Notes",
            windowTitle: "Draft",
            wasAIProcessed: true,
            transcriptionDurationMilliseconds: 272,
            parakeetProcessingDurationMilliseconds: 47,
            aiProcessingDurationMilliseconds: 181,
            aiTokensPerSecond: 987.7
        )

        let decoded = try JSONDecoder().decode(
            TranscriptionHistoryEntry.self,
            from: JSONEncoder().encode(entry)
        )

        XCTAssertEqual(decoded.transcriptionDurationMilliseconds, 272)
        XCTAssertEqual(decoded.parakeetProcessingDurationMilliseconds, 47)
        XCTAssertEqual(decoded.aiProcessingDurationMilliseconds, 181)
        XCTAssertEqual(decoded.aiTokensPerSecond, 987.7)
    }

    func testOlderTranscriptionHistoryEntryWithoutProcessingTimesStillDecodes() throws {
        struct LegacyEntry: Encodable {
            let id = UUID()
            let timestamp = Date(timeIntervalSince1970: 1000)
            let rawText = "raw"
            let processedText = "clean"
            let appName = "Notes"
            let windowTitle = "Draft"
            let characterCount = 5
            let wasAIProcessed = true
            let processingModel: String? = "fluid-1"
            let aiProcessingError: String? = nil
            let audio: DictationAudioMetadata? = nil
        }

        let decoded = try JSONDecoder().decode(
            TranscriptionHistoryEntry.self,
            from: JSONEncoder().encode(LegacyEntry())
        )

        XCTAssertNil(decoded.transcriptionDurationMilliseconds)
        XCTAssertNil(decoded.parakeetProcessingDurationMilliseconds)
        XCTAssertNil(decoded.aiProcessingDurationMilliseconds)
        XCTAssertNil(decoded.aiTokensPerSecond)
    }

    func testASRResultKeepsParakeetProcessingTimeSeparate() {
        let parakeet = ASRTranscriptionResult(
            text: "hello",
            parakeetProcessingDurationMilliseconds: 47
        )
        let anotherProvider = ASRTranscriptionResult(text: "hello")

        XCTAssertEqual(parakeet.parakeetProcessingDurationMilliseconds, 47)
        XCTAssertNil(anotherProvider.parakeetProcessingDurationMilliseconds)
    }

    func testTranscriptionStartSound_noneOptionHasNoFile() {
        XCTAssertEqual(SettingsStore.TranscriptionStartSound.none.displayName, "None")
        XCTAssertNil(SettingsStore.TranscriptionStartSound.none.startSoundFileName)
    }

    func testTranscriptionStartSound_legacyDisabledToggleMigratesToNone() {
        self.withRestoredDefaults(keys: [self.enableTranscriptionSoundsKey, self.transcriptionStartSoundKey]) {
            let defaults = UserDefaults.standard
            defaults.set(false, forKey: self.enableTranscriptionSoundsKey)
            defaults.set(SettingsStore.TranscriptionStartSound.fluidSfx1.rawValue, forKey: self.transcriptionStartSoundKey)

            let value = SettingsStore.shared.transcriptionStartSound

            XCTAssertEqual(value, .none)
            XCTAssertNil(defaults.object(forKey: self.enableTranscriptionSoundsKey))
            XCTAssertEqual(defaults.string(forKey: self.transcriptionStartSoundKey), SettingsStore.TranscriptionStartSound.none.rawValue)
        }
    }

    func testTranscriptionStartSound_legacyEnabledToggleKeepsSelectedSound() {
        self.withRestoredDefaults(keys: [self.enableTranscriptionSoundsKey, self.transcriptionStartSoundKey]) {
            let defaults = UserDefaults.standard
            defaults.set(true, forKey: self.enableTranscriptionSoundsKey)
            defaults.set(SettingsStore.TranscriptionStartSound.fluidSfx2.rawValue, forKey: self.transcriptionStartSoundKey)

            let value = SettingsStore.shared.transcriptionStartSound

            XCTAssertEqual(value, .fluidSfx2)
            XCTAssertNil(defaults.object(forKey: self.enableTranscriptionSoundsKey))
            XCTAssertEqual(defaults.string(forKey: self.transcriptionStartSoundKey), SettingsStore.TranscriptionStartSound.fluidSfx2.rawValue)
        }
    }

    func testDictionaryTransferDocument_encodesSimpleUserFormat() throws {
        let document = DictionaryTransferDocument(
            replacements: [
                DictionaryTransferReplacement(from: ["fluid voice", "fluid boys"], to: "FluidVoice"),
            ],
            customWords: ["FluidVoice", "GEMBA-E"]
        )

        let data = try DictionaryTransferService.shared.encode(document)
        let json = String(data: data, encoding: .utf8) ?? ""
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let replacements = try XCTUnwrap(root["replacements"] as? [[String: Any]])
        let firstReplacement = try XCTUnwrap(replacements.first)

        XCTAssertEqual(firstReplacement["from"] as? [String], ["fluid voice", "fluid boys"])
        XCTAssertEqual(firstReplacement["to"] as? String, "FluidVoice")
        XCTAssertEqual(root["customWords"] as? [String], ["FluidVoice", "GEMBA-E"])
        XCTAssertFalse(json.contains("\"triggers\""))
        XCTAssertFalse(json.contains("\"replacement\""))
        XCTAssertFalse(json.contains("\"aliases\""))
    }

    func testDictionaryTransferImport_replaceMapsSimpleFormatToStores() throws {
        let document = DictionaryTransferDocument(
            replacements: [
                DictionaryTransferReplacement(from: [" Fluid Voice ", "FLUID BOYS", ""], to: " FluidVoice "),
            ],
            customWords: [" FluidVoice ", "fluidvoice", " Barath "]
        )
        let existingReplacement = SettingsStore.CustomDictionaryEntry(triggers: ["old"], replacement: "Old")
        let existingWord = ParakeetVocabularyStore.VocabularyConfig.Term(text: "OldWord", weight: 13.0)

        let state = try DictionaryTransferService.importState(
            document: document,
            mode: .replace,
            currentReplacements: [existingReplacement],
            currentCustomWords: [existingWord]
        )

        XCTAssertEqual(state.replacements.count, 1)
        XCTAssertEqual(state.replacements.first?.triggers, ["Fluid Voice", "FLUID BOYS"])
        XCTAssertEqual(state.replacements.first?.replacement, "FluidVoice")
        XCTAssertEqual(state.customWords.map(\.text), ["FluidVoice", "Barath"])
        XCTAssertEqual(state.customWords.map(\.weight), [10.0, 10.0])
        XCTAssertEqual(state.customWords.map(\.aliases), [[], []])
    }

    func testDictionaryTransferImport_mergeDedupesAndMovesDuplicateTriggers() throws {
        let oldReplacement = SettingsStore.CustomDictionaryEntry(
            triggers: ["fluid voice", "old trigger"],
            replacement: "Old"
        )
        let existingReplacement = SettingsStore.CustomDictionaryEntry(
            triggers: ["fluid boys"],
            replacement: "FluidVoice"
        )
        let existingWord = ParakeetVocabularyStore.VocabularyConfig.Term(
            text: "Barath",
            weight: 13.0,
            aliases: ["barath w"]
        )
        let document = DictionaryTransferDocument(
            replacements: [
                DictionaryTransferReplacement(from: ["fluid voice", "fluid boys"], to: "FluidVoice"),
            ],
            customWords: ["barath", "GEMBA-E"]
        )

        let state = try DictionaryTransferService.importState(
            document: document,
            mode: .merge,
            currentReplacements: [oldReplacement, existingReplacement],
            currentCustomWords: [existingWord]
        )

        let fluidVoiceEntry = try XCTUnwrap(state.replacements.first { $0.replacement == "FluidVoice" })
        let oldEntry = try XCTUnwrap(state.replacements.first { $0.replacement == "Old" })
        let barathTerm = try XCTUnwrap(state.customWords.first { $0.text == "Barath" })
        let gembaeTerm = try XCTUnwrap(state.customWords.first { $0.text == "GEMBA-E" })

        XCTAssertEqual(Set(fluidVoiceEntry.triggers), Set(["fluid voice", "fluid boys"]))
        XCTAssertEqual(oldEntry.triggers, ["old trigger"])
        XCTAssertEqual(barathTerm.weight, 13.0)
        XCTAssertEqual(barathTerm.aliases, ["barath w"])
        XCTAssertEqual(gembaeTerm.weight, 10.0)
    }

    func testDictionaryTransferImport_acceptsAppStyleReplacementKeysAndSingleFromValue() throws {
        let json = """
        {
          "replacements": [
            {
              "from": "fluid voice",
              "to": "FluidVoice"
            },
            {
              "triggers": ["gemba e"],
              "replacement": "GEMBA-E"
            }
          ]
        }
        """

        let document = try DictionaryTransferService.shared.decode(Data(json.utf8))
        let state = try DictionaryTransferService.importState(
            document: document,
            mode: .replace,
            currentReplacements: [],
            currentCustomWords: []
        )

        XCTAssertEqual(state.replacements.map(\.triggers), [["fluid voice"], ["gemba e"]])
        XCTAssertEqual(state.replacements.map(\.replacement), ["FluidVoice", "GEMBA-E"])
    }

    func testDictionaryTransferImport_acceptsLocalAPIReplacementItemsResponse() throws {
        let json = """
        {
          "count": 1,
          "items": [
            {
              "triggers": ["fluid voice"],
              "replacement": "FluidVoice"
            }
          ]
        }
        """

        let document = try DictionaryTransferService.shared.decode(Data(json.utf8))
        let state = try DictionaryTransferService.importState(
            document: document,
            mode: .replace,
            currentReplacements: [],
            currentCustomWords: []
        )

        XCTAssertEqual(state.replacements.first?.triggers, ["fluid voice"])
        XCTAssertEqual(state.replacements.first?.replacement, "FluidVoice")
        XCTAssertEqual(state.customWords.count, 0)
    }

    func testDictionaryTransferImportFeedsActualReplacementPath() throws {
        defer { ASRService.invalidateDictionaryCache() }
        let document = DictionaryTransferDocument(
            replacements: [
                DictionaryTransferReplacement(from: ["fluid voice"], to: "FluidVoice"),
            ],
            customWords: []
        )
        let state = try DictionaryTransferService.importState(
            document: document,
            mode: .replace,
            currentReplacements: [],
            currentCustomWords: []
        )

        self.withRestoredDefaults(keys: [self.customDictionaryEntriesKey]) {
            SettingsStore.shared.customDictionaryEntries = state.replacements
            ASRService.invalidateDictionaryCache()

            XCTAssertEqual(
                ASRService.applyCustomDictionary("I use fluid voice daily."),
                "I use FluidVoice daily."
            )
        }
    }

    func testCustomDictionaryReplacementTreatsReplacementTextLiterally() {
        defer { ASRService.invalidateDictionaryCache() }
        let entry = SettingsStore.CustomDictionaryEntry(
            triggers: ["dollar path"],
            replacement: #"$5 \path"#
        )

        self.withRestoredDefaults(keys: [self.customDictionaryEntriesKey]) {
            SettingsStore.shared.customDictionaryEntries = [entry]
            ASRService.invalidateDictionaryCache()

            XCTAssertEqual(
                ASRService.applyCustomDictionary("Use dollar path now."),
                #"Use $5 \path now."#
            )
        }
    }

    #if arch(arm64)
    func testPronunciationDictionaryLabelsUseLastDuplicateEntry() {
        let id = UUID()
        let labels = FluidAudioProvider.dictionaryLabels(from: [
            SettingsStore.CustomDictionaryEntry(id: id, triggers: ["old"], replacement: "Old"),
            SettingsStore.CustomDictionaryEntry(id: id, triggers: ["new"], replacement: "New"),
        ])

        XCTAssertEqual(labels, [id: "New"])
    }
    #endif

    func testCustomDictionaryReplacementMatchesPunctuationTriggers() {
        defer { ASRService.invalidateDictionaryCache() }
        let entry = SettingsStore.CustomDictionaryEntry(
            triggers: [",,", ","],
            replacement: ","
        )

        self.withRestoredDefaults(keys: [self.customDictionaryEntriesKey]) {
            SettingsStore.shared.customDictionaryEntries = [entry]
            ASRService.invalidateDictionaryCache()

            XCTAssertEqual(
                ASRService.applyCustomDictionary("Hello,, world."),
                "Hello, world."
            )
            XCTAssertEqual(
                ASRService.applyCustomDictionary("Hello, world."),
                "Hello, world."
            )
        }
    }

    func testSlashCommandFormattingLeavesNonCommandSlashUsageAlone() {
        let text = "Use 1/2 and and/or. Open src slash services. Go to https slash slash example dot com. Slash and burn."

        XCTAssertEqual(
            ASRService.applySlashCommandFormatting(text),
            text
        )
    }

    func testLiteralFormattingCanBeDisabled() {
        self.withRestoredDefaults(keys: [self.literalDictationFormattingEnabledKey]) {
            UserDefaults.standard.removeObject(forKey: self.literalDictationFormattingEnabledKey)
            XCTAssertFalse(SettingsStore.shared.literalDictationFormattingEnabled)

            UserDefaults.standard.set(false, forKey: self.literalDictationFormattingEnabledKey)

            XCTAssertEqual(ASRService.applySlashCommandFormatting("slash compact"), "slash compact")
            XCTAssertEqual(ASRService.applyMentionFormatting("mention Paul"), "mention Paul")
            XCTAssertEqual(
                ASRService.makeDictationLiteralOutputPlan(
                    for: "/compact ",
                    appName: "Codex",
                    bundleID: "com.openai.codex"
                ).plainText,
                "/compact "
            )
        }
    }

    func testMentionFormattingLeavesProseAlone() {
        let text = "I am at the store. Meet me at lunch. I am at Paul. Look at Paul's message."

        XCTAssertEqual(
            ASRService.applyMentionFormatting(text, appName: "Slack", bundleID: "com.tinyspeck.slackmacgap"),
            text
        )
    }

    func testMentionOutputPlanDoesNotAutoConfirmAutocomplete() {
        let plan = ASRService.makeDictationLiteralOutputPlan(
            for: "@Paul can you check this",
            appName: "Slack",
            bundleID: "com.tinyspeck.slackmacgap"
        )

        XCTAssertEqual(plan.steps, [.text("@Paul can you check this")])
        XCTAssertEqual(plan.plainText, "@Paul can you check this")
    }

    func testMentionOutputPlanStaysPlainOutsideMentionApps() {
        let text = "@Paul can you check this"

        XCTAssertEqual(
            ASRService.makeDictationLiteralOutputPlan(
                for: text,
                appName: "Notes",
                bundleID: "com.apple.Notes"
            ).steps,
            [.text(text)]
        )
    }

    func testSpokenPunctuationFormattingRequiresDictionaryPrefix() {
        self.withRestoredDefaults(keys: self.punctuationFormattingDefaultsKeys) {
            UserDefaults.standard.set(true, forKey: self.autoConvertPunctuationEnabledKey)

            XCTAssertEqual(
                ASRService.applySpokenPunctuationFormatting(
                    "Hello literal comma world literal question mark literal open paren yes literal close paren literal quote done literal quote"
                ),
                "Hello, world? (yes) \"done\""
            )
            XCTAssertEqual(
                ASRService.applySpokenPunctuationFormatting("Hello comma world question mark"),
                "Hello comma world question mark"
            )
        }
    }

    func testSpokenPunctuationFormattingConvertsCodeAndContactPunctuationWithPrefix() {
        self.withRestoredDefaults(keys: self.punctuationFormattingDefaultsKeys) {
            UserDefaults.standard.set(true, forKey: self.autoConvertPunctuationEnabledKey)

            XCTAssertEqual(
                ASRService.applySpokenPunctuationFormatting(
                    "email literal at the rate example literal dot com literal slash help literal underscore me"
                ),
                "email@example.com/help_me"
            )
            XCTAssertEqual(
                ASRService.applySpokenPunctuationFormatting(
                    "email literal at sign example literal dot com",
                    appName: "Codex",
                    bundleID: "com.openai.codex"
                ),
                "email@example.com"
            )
            XCTAssertEqual(
                ASRService.applySpokenPunctuationFormatting("email at sign example"),
                "email at sign example"
            )
            XCTAssertEqual(
                ASRService.applySpokenPunctuationFormatting("x literal hyphen ray costs 50 literal percent"),
                "x-ray costs 50%"
            )
            XCTAssertEqual(
                ASRService.applySpokenPunctuationFormatting("a literal plus b literal equals c"),
                "a + b = c"
            )
            XCTAssertEqual(
                ASRService.applySpokenPunctuationFormatting("plus equal percent"),
                "plus equal percent"
            )
            XCTAssertEqual(
                ASRService.applySpokenPunctuationFormatting("literal plus literal equal 50 literal percent"),
                "+ = 50%"
            )
            XCTAssertEqual(
                ASRService.applySpokenPunctuationFormatting("plus I need the normal word"),
                "plus I need the normal word"
            )
        }
    }

    func testSpokenPunctuationFormattingKeepsBareDotInProse() {
        self.withRestoredDefaults(keys: self.punctuationFormattingDefaultsKeys) {
            UserDefaults.standard.set(true, forKey: self.autoConvertPunctuationEnabledKey)

            XCTAssertEqual(
                ASRService.applySpokenPunctuationFormatting("the polka dot dress"),
                "the polka dot dress"
            )
            XCTAssertEqual(
                ASRService.applySpokenPunctuationFormatting("example literal dot com"),
                "example.com"
            )
            XCTAssertEqual(
                ASRService.applySpokenPunctuationFormatting("version 1 literal dot 2"),
                "version 1.2"
            )
        }
    }

    func testSpokenPunctuationFormattingCleansGeneratedCommaNoiseWithPrefix() {
        self.withRestoredDefaults(keys: self.punctuationFormattingDefaultsKeys) {
            UserDefaults.standard.set(true, forKey: self.autoConvertPunctuationEnabledKey)

            XCTAssertEqual(
                ASRService.applySpokenPunctuationFormatting("literal hyphen literal comma literal hyphen literal comma literal hyphen"),
                "---"
            )
            XCTAssertEqual(
                ASRService.applySpokenPunctuationFormatting("50 literal comma literal percent"),
                "50%"
            )
            XCTAssertEqual(
                ASRService.applySpokenPunctuationFormatting("literal open bracket literal comma literal close bracket"),
                "[]"
            )
            XCTAssertEqual(
                ASRService.applySpokenPunctuationFormatting("literal open paren literal comma literal close paren"),
                "()"
            )
            XCTAssertEqual(
                ASRService.applySpokenPunctuationFormatting("literal question mark literal comma literal exclamation mark"),
                "?!"
            )
        }
    }

    func testSpokenPunctuationFormattingPreservesExistingCommasNearSymbols() {
        self.withRestoredDefaults(keys: self.punctuationFormattingDefaultsKeys) {
            UserDefaults.standard.set(true, forKey: self.autoConvertPunctuationEnabledKey)

            XCTAssertEqual(
                ASRService.applySpokenPunctuationFormatting("Thanks, @Sam"),
                "Thanks, @Sam"
            )
            XCTAssertEqual(
                ASRService.applySpokenPunctuationFormatting("Use C++, now"),
                "Use C++, now"
            )
            XCTAssertEqual(
                ASRService.applySpokenPunctuationFormatting("-,-,-"),
                "-,-,-"
            )
            XCTAssertEqual(
                ASRService.applySpokenPunctuationFormatting("50, %"),
                "50, %"
            )
        }
    }

    func testSpokenPunctuationFormattingRespectsSetting() {
        self.withRestoredDefaults(keys: self.punctuationFormattingDefaultsKeys) {
            UserDefaults.standard.set(false, forKey: self.autoConvertPunctuationEnabledKey)

            XCTAssertEqual(
                ASRService.applySpokenPunctuationFormatting("Hello literal comma world literal question mark"),
                "Hello literal comma world literal question mark"
            )
        }
    }

    func testSpokenPunctuationFormattingUsesCustomPrefixAndRules() {
        self.withRestoredDefaults(keys: self.punctuationFormattingDefaultsKeys) {
            let settings = SettingsStore.shared
            UserDefaults.standard.set(true, forKey: self.autoConvertPunctuationEnabledKey)
            settings.punctuationDictionaryPrefix = "type"
            settings.punctuationDictionaryRules = [
                SettingsStore.PunctuationDictionaryRule(
                    aliases: ["right arrow", "arrow"],
                    symbol: "->"
                ),
            ]

            XCTAssertEqual(
                ASRService.applySpokenPunctuationFormatting("type right arrow"),
                "->"
            )
            XCTAssertEqual(
                ASRService.applySpokenPunctuationFormatting("literal right arrow"),
                "literal right arrow"
            )
            XCTAssertEqual(
                ASRService.applySpokenPunctuationFormatting("type comma"),
                "type comma"
            )
        }
    }

    func testSpokenPunctuationFormattingUsesEditedRules() {
        self.withRestoredDefaults(keys: self.punctuationFormattingDefaultsKeys) {
            let settings = SettingsStore.shared
            UserDefaults.standard.set(true, forKey: self.autoConvertPunctuationEnabledKey)
            settings.punctuationDictionaryRules = [
                SettingsStore.PunctuationDictionaryRule(
                    aliases: ["full stop"],
                    symbol: "."
                ),
            ]

            XCTAssertEqual(
                ASRService.applySpokenPunctuationFormatting("literal full stop"),
                "."
            )
            XCTAssertEqual(
                ASRService.applySpokenPunctuationFormatting("literal period"),
                "literal period"
            )
        }
    }

    func testTerminalLiteralAutocompleteSpacingLeavesNonAutocompleteTextAlone() {
        XCTAssertEqual(
            ASRService.applyTerminalLiteralAutocompleteSpacing(
                "/model ",
                appName: "Notes",
                bundleID: "com.apple.Notes"
            ),
            "/model "
        )
        XCTAssertEqual(
            ASRService.applyTerminalLiteralAutocompleteSpacing(
                "Run /status please ",
                appName: "Codex",
                bundleID: "com.openai.codex"
            ),
            "Run /status please "
        )
        XCTAssertEqual(
            ASRService.applyTerminalLiteralAutocompleteSpacing(
                "@Paul can you check this ",
                appName: "Slack",
                bundleID: "com.tinyspeck.slackmacgap"
            ),
            "@Paul can you check this "
        )
    }

    func testSlashCommandOutputPlanDoesNotAutoConfirmAutocomplete() {
        XCTAssertEqual(
            ASRService.makeDictationLiteralOutputPlan(
                for: "/goal update the plan",
                appName: "Codex",
                bundleID: "com.openai.codex"
            ).steps,
            [.text("/goal update the plan")]
        )
        XCTAssertEqual(
            ASRService.makeDictationLiteralOutputPlan(
                for: "Run /status please",
                appName: "Codex",
                bundleID: "com.openai.codex"
            ).steps,
            [.text("Run /status please")]
        )
    }
}

extension DictationE2ETests {
    func testDictionaryPlaygroundRendersWithoutStartingCaptureOrChangingWords() async {
        let entries = SettingsStore.shared.customDictionaryEntries
        var actions = 0
        for width in [420.0, 640.0] {
            for scheme in [ColorScheme.dark, .light] {
                let view = DictionaryWordPlayground(word: "FluidVoice", onPracticeMore: { actions += 1 }, busy: .constant(false))
                    .padding(24)
                    .frame(width: width, height: 560, alignment: .top)
                    .background(scheme == .dark ? Color(white: 0.12) : Color(white: 0.96))
                    .appTheme(.adaptive(accent: FluidBrandColors.blue, colorScheme: scheme))
                    .environment(\.colorScheme, scheme)
                    .environmentObject(AppServices.shared)
                let host = NSHostingView(rootView: view)
                let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 560), styleMask: [.borderless], backing: .buffered, defer: false)
                window.contentView = host
                window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
                window.isReleasedWhenClosed = false
                defer { window.close() }
                window.orderFrontRegardless()
                host.layoutSubtreeIfNeeded()
                host.displayIfNeeded()
                await Task.yield()
            }
        }
        XCTAssertEqual(actions, 0)
        XCTAssertEqual(SettingsStore.shared.customDictionaryEntries, entries)
    }

    func testDictionaryGlowAudioResponseIsBoundedAndHandlesInvalidLevels() {
        XCTAssertEqual(DictionaryGlowResponse.energy(for: 0), 0)
        XCTAssertEqual(DictionaryGlowResponse.energy(for: -1), 0)
        XCTAssertEqual(DictionaryGlowResponse.energy(for: .nan), 0)
        XCTAssertEqual(DictionaryGlowResponse.energy(for: .infinity), 0)
        XCTAssertEqual(DictionaryGlowResponse.energy(for: 2), 1)
        XCTAssertGreaterThan(DictionaryGlowResponse.energy(for: 0.7), DictionaryGlowResponse.energy(for: 0.1))
    }

    func testDictionaryPlaygroundMatchesWholeWordsWithoutTreatingSimilarWordsAsSuccess() {
        XCTAssertTrue(DictionaryWordTestResult.containsWord("FluidVoice", in: "I use FluidVoice."))
        XCTAssertTrue(DictionaryWordTestResult.containsWord("ChatGPT", in: "Try chatgpt!"))
        XCTAssertTrue(DictionaryWordTestResult.containsWord("C++", in: "I write C++."))
        XCTAssertTrue(DictionaryWordTestResult.containsWord("New York", in: "Visit New York."))
        XCTAssertFalse(DictionaryWordTestResult.containsWord("cat", in: "The category changed."))
        XCTAssertFalse(DictionaryWordTestResult.containsWord("ChatGPT", in: "Chat GPT"))
        XCTAssertFalse(DictionaryWordTestResult.containsWord("", in: "Anything"))
        XCTAssertFalse(DictionaryWordTestResult.containsWord("FluidVoice", in: ""))
    }

    func testDictionaryPlaygroundDoesNotChangeStateWithoutDictionaryCapture() async {
        let asr = ASRService()
        asr.finalText = "Existing output"
        let entries = SettingsStore.shared.customDictionaryEntries
        let result = await asr.stop(forDictionaryTesting: true)
        XCTAssertEqual(result, "")
        XCTAssertEqual(asr.finalText, "Existing output")
        XCTAssertNil(asr.dictionaryCaptureToken)
        XCTAssertEqual(SettingsStore.shared.customDictionaryEntries, entries)
        XCTAssertFalse(asr.isRunning)
    }

    func testDictionaryTrainingRejectsOversizedResponsesButAllowsSplitWordsAndPhrases() {
        XCTAssertTrue(CustomDictionaryTrainingMerge.isOversizedResponse("The word I want you to learn is FluidVoice", intendedReplacement: "FluidVoice"))
        XCTAssertFalse(CustomDictionaryTrainingMerge.isOversizedResponse("you for bee", intendedReplacement: "U4B"))
        XCTAssertFalse(CustomDictionaryTrainingMerge.isOversizedResponse("fluid boys", intendedReplacement: "FluidVoice"))
        XCTAssertFalse(CustomDictionaryTrainingMerge.isOversizedResponse("University of California at Los Angeles", intendedReplacement: "University of California at Los Angeles"))
        XCTAssertFalse(CustomDictionaryTrainingMerge.isOversizedResponse("", intendedReplacement: "FluidVoice"))
    }

    func testDictionaryTrainingNormalizesSamplesAndIgnoresIntendedText() {
        let triggers = CustomDictionaryTrainingMerge.normalizedTriggers(
            from: [" Fluid Voice. ", "FluidVoice", "fluid voice", " "],
            intendedReplacement: "FluidVoice"
        )

        XCTAssertEqual(triggers, ["fluid voice"])
    }

    func testPronunciationTrainingCanSaveAlreadyCorrectWordWithoutInventingMisheardAliases() async throws {
        let untouched = SettingsStore.CustomDictionaryEntry(triggers: ["other phrase"], replacement: "Other")
        let entries = CustomDictionaryTrainingMerge.mergedEntries(
            current: [untouched], replacement: "Barath", triggers: [], savePronunciation: true
        )
        let entry = try XCTUnwrap(entries.first)
        XCTAssertEqual(entry.replacement, "Barath")
        XCTAssertEqual(entry.triggers, ["barath"])
        XCTAssertEqual(entries.last, untouched)

        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("Pronunciation-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let store = PronunciationDictionaryStore(fileURL: fileURL)
        let enrollments = (0..<3).map { _ in
            PronunciationEnrollmentCapture(values: [1, 0], sourceFrameCount: 3, modelKey: "parakeet-v3")
        }
        try await store.upsert(dictionaryEntryID: entry.id, label: entry.replacement, modelKey: "parakeet-v3", enrollments: enrollments)
        let restored = await PronunciationDictionaryStore(fileURL: fileURL).allProfiles()
        XCTAssertEqual(restored.first?.dictionaryEntryID, entry.id)
        XCTAssertEqual(restored.first?.enrollments.count, 3)
        XCTAssertEqual(restored.first?.label, "Barath")
    }

    func testBasicTrainingAlreadyCorrectWordStillDoesNotCreateReplacement() {
        let entry = SettingsStore.CustomDictionaryEntry(triggers: ["other phrase"], replacement: "Other")
        XCTAssertEqual(
            CustomDictionaryTrainingMerge.mergedEntries(current: [entry], replacement: "Barath", triggers: []),
            [entry]
        )
        XCTAssertEqual(
            CustomDictionaryTrainingMerge.mergedEntries(current: [entry], replacement: " ", triggers: [], savePronunciation: true),
            [entry]
        )
    }

    func testPronunciationOnlyRetrainingKeepsExistingIdentityAndCorrections() {
        let entry = SettingsStore.CustomDictionaryEntry(triggers: ["bar at"], replacement: "Barath")
        let entries = CustomDictionaryTrainingMerge.mergedEntries(
            current: [entry], replacement: "Barath", triggers: [], savePronunciation: true
        )
        XCTAssertEqual(entries, [entry])
    }

    func testDictionaryTrainingMergeDedupesAndMovesDuplicateTriggers() {
        let oldReplacement = SettingsStore.CustomDictionaryEntry(
            triggers: ["Fluid Voice.", "old trigger"],
            replacement: "Old"
        )
        let existingReplacement = SettingsStore.CustomDictionaryEntry(
            triggers: ["fluid boys"],
            replacement: "FluidVoice"
        )

        let entries = CustomDictionaryTrainingMerge.mergedEntries(
            current: [existingReplacement, oldReplacement],
            replacement: " FluidVoice ",
            triggers: ["Fluid Voice.", "fluid boys", "FluidVoice", ""]
        )

        let fluidVoiceEntry = entries.first { $0.replacement == "FluidVoice" }
        let oldEntry = entries.first { $0.replacement == "Old" }

        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(entries.map(\.replacement), ["FluidVoice", "Old"])
        XCTAssertEqual(Set(fluidVoiceEntry?.triggers ?? []), Set(["fluid voice", "fluid boys"]))
        XCTAssertEqual(oldEntry?.triggers, ["old trigger"])
    }

    func testDictionaryTrainingNewReplacementPrependsEntry() {
        let existingReplacement = SettingsStore.CustomDictionaryEntry(
            triggers: ["existing trigger"],
            replacement: "Existing"
        )

        let entries = CustomDictionaryTrainingMerge.mergedEntries(
            current: [existingReplacement],
            replacement: "FluidVoice",
            triggers: ["fluid voice"]
        )

        XCTAssertEqual(entries.map(\.replacement), ["FluidVoice", "Existing"])
        XCTAssertEqual(entries.first?.triggers, ["fluid voice"])
    }

    func testDictionaryTrainingPreservesCapitalizationCorrection() {
        let entries = CustomDictionaryTrainingMerge.mergedEntries(
            current: [],
            replacement: "DFlash",
            triggers: ["Dflash"]
        )

        XCTAssertEqual(entries.first?.replacement, "DFlash")
        XCTAssertEqual(entries.first?.triggers, ["dflash"])
    }

    func testDictionaryTrainingUpdatesExistingReplacementCapitalization() {
        let existing = SettingsStore.CustomDictionaryEntry(
            triggers: ["d flash"],
            replacement: "Dflash"
        )

        let entries = CustomDictionaryTrainingMerge.mergedEntries(
            current: [existing],
            replacement: "DFlash",
            triggers: ["Dflash"]
        )

        XCTAssertEqual(entries.first?.id, existing.id)
        XCTAssertEqual(entries.first?.replacement, "DFlash")
        XCTAssertEqual(Set(entries.first?.triggers ?? []), Set(["d flash", "dflash"]))
    }

    func testManualDictionaryEntryParsesCommaSeparatedVariants() {
        XCTAssertEqual(
            CustomDictionaryManualEntry.normalizedDraftTriggers("fluid voice, fluid boys, fluid voice"),
            ["fluid voice", "fluid boys"]
        )
    }

    func testManualDictionaryEntryPreservesLiteralCommas() {
        XCTAssertEqual(CustomDictionaryManualEntry.normalizedDraftTriggers(","), [","])
        XCTAssertEqual(CustomDictionaryManualEntry.normalizedDraftTriggers(",,"), [",,"])
    }

    func testAutomaticDictionaryCorrectionDetectsEditedWordInsideDictation() {
        let before = "Notes: I met Barad yesterday."
        let after = "Notes: I met Barath yesterday."
        let insertedRange = (before as NSString).range(of: "I met Barad yesterday.")

        let candidate = AutomaticDictionaryCorrectionDetector.candidate(
            before: before,
            after: after,
            insertedRange: insertedRange
        )

        XCTAssertEqual(candidate?.heardText, "Barad")
        XCTAssertEqual(candidate?.correctedText, "Barath")
    }

    func testAutomaticDictionaryCorrectionDetectsInsertionOnlySpellingFix() {
        let before = "Barat joined the call"
        let after = "Barath joined the call"
        let insertedRange = NSRange(location: 0, length: (before as NSString).length)

        let candidate = AutomaticDictionaryCorrectionDetector.candidate(
            before: before,
            after: after,
            insertedRange: insertedRange
        )

        XCTAssertEqual(candidate?.heardText, "Barat")
        XCTAssertEqual(candidate?.correctedText, "Barath")
    }

    func testAutomaticDictionaryCorrectionDetectsInsertionAtDictationEnd() {
        let before = "Barat"
        let after = "Barath"
        let insertedRange = NSRange(location: 0, length: (before as NSString).length)
        let change = AutomaticDictionaryCorrectionDetector.textChange(before: before, after: after)

        XCTAssertNotNil(change)
        if let change {
            XCTAssertTrue(AutomaticDictionaryCorrectionDetector.isWordContinuationAtInsertedRangeEnd(
                change,
                after: after,
                insertedRange: insertedRange
            ))
        }
        let candidate = AutomaticDictionaryCorrectionDetector.candidate(
            before: before,
            after: after,
            insertedRange: insertedRange,
            allowsInsertionAtEnd: true
        )
        XCTAssertEqual(candidate?.heardText, "Barat")
        XCTAssertEqual(candidate?.correctedText, "Barath")
    }

    func testAutomaticDictionaryCorrectionRejectsNewWordAtDictationEnd() {
        let before = "FluidVoice works"
        let after = "FluidVoice works well"
        let insertedRange = NSRange(location: 0, length: (before as NSString).length)
        let change = AutomaticDictionaryCorrectionDetector.textChange(before: before, after: after)

        XCTAssertNotNil(change)
        if let change {
            XCTAssertFalse(AutomaticDictionaryCorrectionDetector.isWordContinuationAtInsertedRangeEnd(
                change,
                after: after,
                insertedRange: insertedRange
            ))
        }
    }

    #if arch(arm64)
    func testPronunciationReplacementPreservesPunctuationAndSpacing() {
        let replacements = [
            FluidAudioProvider.PronunciationTextReplacement(wordRange: 1...1, label: "Barath"),
        ]

        XCTAssertEqual(
            FluidAudioProvider.applyingPronunciationReplacements(
                to: "Hi,  Barad! How are you?",
                wordTexts: ["Hi,", "Barad!", "How", "are", "you?"],
                replacements: replacements
            ),
            "Hi,  Barath! How are you?"
        )
    }

    func testFinalLeadInPadsShortDictationOnly() {
        let lead = FluidAudioProvider.finalLeadInSamples
        XCTAssertTrue(FluidAudioProvider.usesFinalLeadIn(sampleCount: 16_000, hasPronunciationProfiles: false))
        XCTAssertTrue(FluidAudioProvider.usesFinalLeadIn(sampleCount: 240_000 - lead, hasPronunciationProfiles: false))
        XCTAssertFalse(FluidAudioProvider.usesFinalLeadIn(sampleCount: 240_000 - lead + 1, hasPronunciationProfiles: false))
        XCTAssertFalse(FluidAudioProvider.usesFinalLeadIn(sampleCount: 16_000, hasPronunciationProfiles: true))

        let samples: [Float] = [0.5, -0.25]
        let padded = FluidAudioProvider.withLeadIn(samples)
        XCTAssertEqual(padded.count, lead + samples.count)
        XCTAssertTrue(padded.prefix(lead).allSatisfy { $0 == 0 })
        XCTAssertEqual(Array(padded.suffix(samples.count)), samples)
    }

    func testFinalLeadInTimingsReturnToTheRecordingClock() throws {
        let result = ASRResult(
            text: "hi there",
            confidence: 0.9,
            duration: 1.25,
            processingTime: 0.1,
            tokenTimings: [
                TokenTiming(token: "▁hi", tokenId: 7, startTime: 0.1, endTime: 0.4, confidence: 0.9),
                TokenTiming(token: "▁there", tokenId: 8, startTime: 0.48, endTime: 0.8, confidence: 0.8),
            ]
        )

        let restored = FluidAudioProvider.removingLeadIn(from: result)
        let timings = try XCTUnwrap(restored.tokenTimings)

        XCTAssertEqual(restored.text, result.text)
        XCTAssertEqual(restored.confidence, result.confidence)
        XCTAssertEqual(restored.processingTime, result.processingTime)
        XCTAssertEqual(restored.duration, 1.0, accuracy: 1e-9)
        XCTAssertEqual(timings.map(\.tokenId), [7, 8])
        XCTAssertEqual(timings.map(\.confidence), [0.9, 0.8])
        XCTAssertEqual(timings[0].startTime, 0, accuracy: 1e-9)
        XCTAssertEqual(timings[0].endTime, 0.15, accuracy: 1e-9)
        XCTAssertEqual(timings[1].startTime, 0.23, accuracy: 1e-9)
        XCTAssertEqual(timings[1].endTime, 0.55, accuracy: 1e-9)
        XCTAssertNil(FluidAudioProvider.removingLeadIn(from: ASRResult(text: "", confidence: 0, duration: 0, processingTime: 0)).tokenTimings)
    }
    #endif

    func testPronunciationStoreRejectsInconsistentEnrollments() async {
        let store = PronunciationDictionaryStore()
        let enrollments = [
            PronunciationEnrollmentCapture(values: [1, 2], sourceFrameCount: 1, modelKey: "model-a"),
            PronunciationEnrollmentCapture(values: [1], sourceFrameCount: 1, modelKey: "model-b"),
        ]

        do {
            try await store.upsert(
                dictionaryEntryID: UUID(),
                label: "Barath",
                modelKey: "model-a",
                enrollments: enrollments
            )
            XCTFail("Expected inconsistent enrollment validation to fail")
        } catch {
            XCTAssertEqual(error as? PronunciationDictionaryStoreError, .inconsistentEnrollment)
        }
    }

    func testPronunciationStoreRetainsPriorEnrollmentsWhenRetrained() async throws {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("PronunciationStore-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let store = PronunciationDictionaryStore(fileURL: fileURL)
        let entryID = UUID()

        let initialEnrollments = (0..<8).map { value in
            PronunciationEnrollmentCapture(
                values: [Float(value), Float(value)],
                sourceFrameCount: 1,
                modelKey: "model-a"
            )
        }
        let retrainedEnrollments = (8..<13).map { value in
            PronunciationEnrollmentCapture(
                values: [Float(value), Float(value)],
                sourceFrameCount: 1,
                modelKey: "model-a"
            )
        }

        try await store.upsert(
            dictionaryEntryID: entryID,
            label: "Barath",
            modelKey: "model-a",
            enrollments: initialEnrollments
        )
        try await store.upsert(
            dictionaryEntryID: entryID,
            label: "Barath",
            modelKey: "model-a",
            enrollments: retrainedEnrollments
        )

        let profiles = await store.profiles(modelKey: "model-a")
        XCTAssertEqual(profiles.count, 1)
        XCTAssertEqual(profiles.first?.enrollments.compactMap(\.values.first), (3..<13).map { Float($0) })
    }

    func testPronunciationStoreRestoreRejectsMalformedProfiles() async {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("PronunciationStore-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let store = PronunciationDictionaryStore(fileURL: fileURL)
        let malformedProfile = PronunciationDictionaryProfile(
            dictionaryEntryID: UUID(),
            label: "Barath",
            modelKey: "model-a",
            hiddenSize: 2,
            enrollments: [PronunciationEnrollmentCapture(values: [1], sourceFrameCount: 1, modelKey: "model-a")]
        )

        do {
            try await store.replaceAllProfiles([malformedProfile])
            XCTFail("Expected malformed profile validation to fail")
        } catch {
            XCTAssertEqual(error as? PronunciationDictionaryStoreError, .inconsistentEnrollment)
        }
    }

    func testPronunciationProfileEditPolicyDiscardsProfileWhenMeaningChanges() {
        XCTAssertTrue(
            PronunciationProfileEditPolicy.shouldDiscardProfile(
                previousReplacement: "Barath",
                updatedReplacement: "FluidVoice"
            )
        )
        XCTAssertFalse(
            PronunciationProfileEditPolicy.shouldDiscardProfile(
                previousReplacement: "Barath",
                updatedReplacement: "BARATH"
            )
        )
    }

    func testPronunciationMatchingRequiresSupportedAppleSiliconModel() {
        #if arch(arm64)
        XCTAssertTrue(SettingsStore.SpeechModel.parakeetTDT.supportsPronunciationMatching)
        XCTAssertTrue(SettingsStore.SpeechModel.parakeetTDTv2.supportsPronunciationMatching)
        #else
        XCTAssertFalse(SettingsStore.SpeechModel.parakeetTDT.supportsPronunciationMatching)
        XCTAssertFalse(SettingsStore.SpeechModel.parakeetTDTv2.supportsPronunciationMatching)
        #endif
        XCTAssertFalse(SettingsStore.SpeechModel.whisperLargeTurbo.supportsPronunciationMatching)
        XCTAssertFalse(SettingsStore.SpeechModel.cohereTranscribeSixBit.supportsPronunciationMatching)
    }

    #if arch(arm64)
    func testLongPronunciationMatchesDeduplicateOverlapAndKeepRepeatedWords() {
        let id = UUID()
        let profile = PronunciationDictionaryProfile(dictionaryEntryID: id, label: "old", modelKey: "v3", hiddenSize: 1, enrollments: [])
        let result = ASRResult(text: "fluid voice and fluid voice", confidence: 1, duration: 120, processingTime: 0, tokenTimings: [
            TokenTiming(token: "▁fluid", tokenId: 1, startTime: 13, endTime: 13.3, confidence: 1),
            TokenTiming(token: "▁voice", tokenId: 2, startTime: 13.3, endTime: 13.6, confidence: 1),
            TokenTiming(token: "▁and", tokenId: 3, startTime: 14, endTime: 14.3, confidence: 1),
            TokenTiming(token: "▁fluid", tokenId: 1, startTime: 110, endTime: 110.3, confidence: 1),
            TokenTiming(token: "▁voice", tokenId: 2, startTime: 110.3, endTime: 110.6, confidence: 1),
        ])
        let hits = [
            PronunciationWindowMatch(prototypeIndex: 0, score: 0.9, frameRange: 162..<170),
            PronunciationWindowMatch(prototypeIndex: 0, score: 0.8, frameRange: 161..<171),
            PronunciationWindowMatch(prototypeIndex: 0, score: 0.9, frameRange: 1375..<1383),
        ]
        XCTAssertEqual(FluidAudioProvider.applyPronunciationMatches(result: result, matches: hits, profiles: [profile], labels: [id: "FluidVoice"]), "FluidVoice and FluidVoice")
        // Deleted dictionary entries and low-confidence hits leave speech untouched.
        XCTAssertEqual(FluidAudioProvider.applyPronunciationMatches(result: result, matches: hits, profiles: [profile], labels: [:]), result.text)
        XCTAssertEqual(
            FluidAudioProvider
                .applyPronunciationMatches(
                    result: result,
                    matches: [PronunciationWindowMatch(prototypeIndex: 0, score: 0.1, frameRange: 162..<170)],
                    profiles: [profile],
                    labels: [id: "FluidVoice"]
                ),
            result.text
        )
        XCTAssertEqual(
            FluidAudioProvider
                .applyPronunciationMatches(
                    result: result,
                    matches: [PronunciationWindowMatch(prototypeIndex: 99, score: 1, frameRange: 162..<170)],
                    profiles: [profile],
                    labels: [id: "FluidVoice"]
                ),
            result.text
        )
    }

    func testPronunciationStreamingTwoMinuteRealAudio() async throws {
        guard let path = ProcessInfo.processInfo.environment["FLUIDVOICE_PRONUNCIATION_AUDIO"] else {
            throw XCTSkip("Set FLUIDVOICE_PRONUNCIATION_AUDIO to the public real-speech fixture")
        }
        let source = try AudioConverter().resampleAudioFile(path: path)
        XCTAssertGreaterThanOrEqual(source.count, 960_000)
        // Repeat a real 60-second recording for a reproducible two-minute repeated-word fixture.
        let minute = Array(source.prefix(960_000))
        let samples = minute + minute
        let id = UUID()
        // Keep the inspection sidecars with the test profile and retire them together.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("pronunciation-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = PronunciationDictionaryStore(fileURL: folder.appendingPathComponent("profiles.json"))
        let entry = SettingsStore.CustomDictionaryEntry(id: id, triggers: [], replacement: "TrainedWord")
        let provider = FluidAudioProvider(
            modelOverride: .parakeetTDT,
            configureWordBoosting: false,
            enhancementOptions: FluidAudioProviderEnhancementOptions(experimentalUnifiedFinalEnabled: false, pronunciationMatchingEnabled: true, customDictionaryEntries: [entry]),
            pronunciationStore: store
        )
        try await provider.prepare()
        let training = try await provider.transcribeDictionaryTraining(Array(minute.prefix(32_000)))
        let capture = try XCTUnwrap(training.pronunciationEnrollment)
        try await store.upsert(dictionaryEntryID: id, label: entry.replacement, modelKey: capture.modelKey, enrollments: [capture, capture, capture])
        // Mirror a saved pronunciation before comparing two inference paths.
        // The first preview must not be the only one with prepared references.
        provider.prepareSavedPronunciations()
        let preparation = try XCTUnwrap(provider.pronunciationReferencePreparationTask)
        await preparation.value
        XCTAssertTrue(provider.pronunciationReferencesReady)
        var fullTimes: [Double] = []
        var stopTimes: [Double] = []
        for run in 0..<4 {
            provider.resetStreamingPreviewCache()
            let batchStart = Date()
            let batch = try await provider.transcribeFinal(samples)
            let batchMs = Date().timeIntervalSince(batchStart) * 1000
            provider.resetStreamingPreviewCache()
            for end in stride(from: 32_000, through: samples.count - 32_000, by: 32_000) {
                if let start = provider.incrementalPreviewDeltaStart(totalSampleCount: end) {
                    _ = try await provider.transcribeStreamingDelta(Array(samples[start..<end]), totalSampleCount: end)
                } else {
                    _ = try await provider.transcribeStreaming(Array(samples.prefix(end)))
                }
            }
            let stop = Date()
            let streamed = try await provider.transcribeFinal(samples)
            let stopMs = Date().timeIntervalSince(stop) * 1000
            XCTAssertEqual(streamed.text, batch.text, "Feed cadence must not change final corrections")
            XCTAssertTrue(streamed.text.contains("TrainedWord"))
            if run > 0 { fullTimes.append(batchMs); stopTimes.append(stopMs) }
        }
        print("PRONUNCIATION_TWO_MINUTE batchMs=\(fullTimes) stopMs=\(stopTimes)")
        // A reset during suspended model work must prevent the old recording from publishing.
        provider.resetStreamingPreviewCache()
        let entered = expectation(description: "Old preview entered")
        let old = Task {
            entered.fulfill()
            return try await provider.transcribeStreaming(samples)
        }
        await fulfillment(of: [entered], timeout: 5)
        provider.resetStreamingPreviewCache()
        do { _ = try await old.value; XCTFail("Stale preview was accepted") } catch is CancellationError {} catch { XCTFail("Unexpected error: \(error)") }
        XCTAssertNil(provider.incrementalPreviewDeltaStart(totalSampleCount: samples.count))
    }
    #endif

    func testDictionaryTrainingAudioCursorResetsAfterBufferGenerationChange() {
        var cursor = DictionaryTrainingAudioCursor(generation: 4)
        cursor.consume(1600)
        cursor.synchronize(generation: 4)
        XCTAssertEqual(cursor.sampleOffset, 1600)

        cursor.synchronize(generation: 5)
        XCTAssertEqual(cursor.sampleOffset, 0)
    }

    func testProgressiveDownloaderRetainsFileByMovingIt() throws {
        let source = FileManager.default.temporaryDirectory
            .appendingPathComponent("FluidVoiceDownloadSource-\(UUID().uuidString)")
        try Data([1, 2, 3]).write(to: source)
        let retained = try ProgressiveFileDownloader.retainDownloadedFile(at: source)
        defer { try? FileManager.default.removeItem(at: retained) }

        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
        XCTAssertEqual(try Data(contentsOf: retained), Data([1, 2, 3]))
    }

    func testAutomaticDictionaryCorrectionIgnoresTypingAfterDictation() {
        let before = "FluidVoice works"
        let after = "FluidVoice works well"
        let insertedRange = NSRange(location: 0, length: (before as NSString).length)

        XCTAssertNil(AutomaticDictionaryCorrectionDetector.candidate(
            before: before,
            after: after,
            insertedRange: insertedRange
        ))
    }

    func testAutomaticDictionaryCorrectionAllowsContinuedCorrectionAtRangeEnd() {
        let change = AutomaticDictionaryTextChange(
            oldRange: NSRange(location: 5, length: 0),
            newRange: NSRange(location: 5, length: 1)
        )
        let insertedRange = NSRange(location: 0, length: 5)

        XCTAssertFalse(AutomaticDictionaryCorrectionDetector.isChangeInsideInsertedRange(
            change,
            insertedRange: insertedRange
        ))
        XCTAssertTrue(AutomaticDictionaryCorrectionDetector.isChangeInsideInsertedRange(
            change,
            insertedRange: insertedRange,
            allowsInsertionAtEnd: true
        ))
    }

    func testAutomaticDictionaryCorrectionKeepsWaitingWhileCaretTouchesCorrectedWord() {
        let correctedRange = NSRange(location: 8, length: 6)

        XCTAssertTrue(AutomaticDictionaryCorrectionDetector.selectionTouchesCandidate(
            NSRange(location: 14, length: 0),
            candidateRange: correctedRange
        ))
        XCTAssertFalse(AutomaticDictionaryCorrectionDetector.selectionTouchesCandidate(
            NSRange(location: 15, length: 0),
            candidateRange: correctedRange
        ))
    }

    func testAutomaticDictionaryCorrectionTreatsSpaceAfterWordAsCompletion() {
        let change = AutomaticDictionaryTextChange(
            oldRange: NSRange(location: 6, length: 0),
            newRange: NSRange(location: 6, length: 1)
        )
        let correctedRange = NSRange(location: 0, length: 6)

        XCTAssertFalse(AutomaticDictionaryCorrectionDetector.changeContinuesCandidate(
            change,
            after: "Barath ",
            candidateRange: correctedRange
        ))
        XCTAssertTrue(AutomaticDictionaryCorrectionDetector.changeContinuesCandidate(
            change,
            after: "Baratha",
            candidateRange: correctedRange
        ))
    }

    func testAutomaticDictionaryCorrectionIgnoresEditOutsideDictation() {
        let before = "Title: I met Barad"
        let after = "Heading: I met Barad"
        let insertedRange = (before as NSString).range(of: "I met Barad")

        XCTAssertNil(AutomaticDictionaryCorrectionDetector.candidate(
            before: before,
            after: after,
            insertedRange: insertedRange
        ))
    }

    func testAutomaticDictionaryCorrectionDetectsCaseOnlyEdit() {
        let before = "Use Dflash today"
        let after = "Use DFlash today"
        let insertedRange = NSRange(location: 0, length: (before as NSString).length)

        let candidate = AutomaticDictionaryCorrectionDetector.candidate(
            before: before,
            after: after,
            insertedRange: insertedRange
        )

        XCTAssertEqual(candidate?.heardText, "Dflash")
        XCTAssertEqual(candidate?.correctedText, "DFlash")
    }

    func testAutomaticDictionaryCorrectionIgnoresPunctuationAndSpacingOnlyEdit() {
        let before = "Use Fluid-Voice today"
        let after = "Use Fluid Voice today"
        let insertedRange = NSRange(location: 0, length: (before as NSString).length)

        XCTAssertNil(AutomaticDictionaryCorrectionDetector.candidate(
            before: before,
            after: after,
            insertedRange: insertedRange
        ))
    }

    func testAutomaticDictionaryCorrectionIgnoresSingleCharacterCorrection() {
        let before = "Choose k today"
        let after = "Choose okay today"
        let insertedRange = NSRange(location: 0, length: (before as NSString).length)

        XCTAssertNil(AutomaticDictionaryCorrectionDetector.candidate(
            before: before,
            after: after,
            insertedRange: insertedRange
        ))
    }

    func testAutomaticDictionarySuggestionRequiresRepeatedCorrection() throws {
        let defaults = try self.makeSuggestionPolicyDefaults()
        let configuration = DictionarySuggestionPolicyConfig()
        let policy = AutomaticDictionarySuggestionPolicy(defaults: defaults, configuration: configuration)
        let candidate = AutomaticDictionaryCorrectionCandidate(heardText: "Barad", correctedText: "Barath")
        let now = Date(timeIntervalSince1970: 1000)

        XCTAssertFalse(policy.shouldShow(candidate, now: now))
        XCTAssertTrue(policy.shouldShow(candidate, now: now.addingTimeInterval(60)))
    }

    func testAutomaticDictionarySuggestionPersistsDismissalCooldown() throws {
        let defaults = try self.makeSuggestionPolicyDefaults()
        var configuration = DictionarySuggestionPolicyConfig()
        configuration.requiredOccurrences = 1
        configuration.dismissedPairCooldown = 100
        let candidate = AutomaticDictionaryCorrectionCandidate(heardText: "Barad", correctedText: "Barath")
        let now = Date(timeIntervalSince1970: 2000)

        let policy = AutomaticDictionarySuggestionPolicy(defaults: defaults, configuration: configuration)
        XCTAssertTrue(policy.shouldShow(candidate, now: now))
        policy.markShown(candidate, now: now)
        policy.record(.dismissed, for: candidate, now: now)

        let restoredPolicy = AutomaticDictionarySuggestionPolicy(defaults: defaults, configuration: configuration)
        XCTAssertFalse(restoredPolicy.shouldShow(candidate, now: now.addingTimeInterval(50)))
        XCTAssertTrue(restoredPolicy.shouldShow(candidate, now: now.addingTimeInterval(101)))
    }

    func testAutomaticDictionarySuggestionAllowsImmediateDifferentCorrection() throws {
        let defaults = try self.makeSuggestionPolicyDefaults()
        var configuration = DictionarySuggestionPolicyConfig()
        configuration.requiredOccurrences = 1
        let policy = AutomaticDictionarySuggestionPolicy(defaults: defaults, configuration: configuration)
        let first = AutomaticDictionaryCorrectionCandidate(heardText: "Claud", correctedText: "Claude")
        let second = AutomaticDictionaryCorrectionCandidate(heardText: "cloud", correctedText: "Claude")
        let now = Date(timeIntervalSince1970: 3500)

        XCTAssertTrue(policy.shouldShow(first, now: now))
        policy.markShown(first, now: now)
        XCTAssertTrue(policy.shouldShow(second, now: now.addingTimeInterval(30)))
    }

    func testAutomaticDictionarySuggestionStopsAfterSessionIgnoreLimit() throws {
        let defaults = try self.makeSuggestionPolicyDefaults()
        var configuration = DictionarySuggestionPolicyConfig()
        configuration.requiredOccurrences = 1
        configuration.dismissedPairCooldown = 0
        let policy = AutomaticDictionarySuggestionPolicy(defaults: defaults, configuration: configuration)
        let now = Date(timeIntervalSince1970: 4000)

        for index in 0..<configuration.maximumSessionIgnores {
            let candidate = AutomaticDictionaryCorrectionCandidate(
                heardText: "heard \(index)",
                correctedText: "corrected \(index)"
            )
            XCTAssertTrue(policy.shouldShow(candidate, now: now.addingTimeInterval(Double(index))))
            policy.markShown(candidate, now: now.addingTimeInterval(Double(index)))
            policy.record(.timedOut, for: candidate, now: now.addingTimeInterval(Double(index)))
        }

        let next = AutomaticDictionaryCorrectionCandidate(heardText: "another error", correctedText: "another word")
        XCTAssertFalse(policy.shouldShow(next, now: now.addingTimeInterval(10)))
    }

    func testAutomaticDictionarySuggestionNeverReturnsAfterAcceptance() throws {
        let defaults = try self.makeSuggestionPolicyDefaults()
        var configuration = DictionarySuggestionPolicyConfig()
        configuration.requiredOccurrences = 1
        let policy = AutomaticDictionarySuggestionPolicy(defaults: defaults, configuration: configuration)
        let candidate = AutomaticDictionaryCorrectionCandidate(heardText: "Barad", correctedText: "Barath")
        let now = Date(timeIntervalSince1970: 5000)

        XCTAssertTrue(policy.shouldShow(candidate, now: now))
        policy.record(.accepted, for: candidate, now: now)
        XCTAssertFalse(policy.shouldShow(candidate, now: now.addingTimeInterval(10_000)))
    }

    func testAutomaticDictionarySuggestionDismissalRemainsTemporary() throws {
        let defaults = try self.makeSuggestionPolicyDefaults()
        var configuration = DictionarySuggestionPolicyConfig()
        configuration.requiredOccurrences = 1
        configuration.dismissedPairCooldown = 0
        configuration.maximumSessionIgnores = 10
        let policy = AutomaticDictionarySuggestionPolicy(defaults: defaults, configuration: configuration)
        let candidate = AutomaticDictionaryCorrectionCandidate(heardText: "Barad", correctedText: "Barath")
        let now = Date(timeIntervalSince1970: 6000)

        for index in 0..<4 {
            let date = now.addingTimeInterval(Double(index))
            XCTAssertTrue(policy.shouldShow(candidate, now: date))
            policy.record(.dismissed, for: candidate, now: date)
        }
        XCTAssertTrue(policy.shouldShow(candidate, now: now.addingTimeInterval(10)))
    }

    func testAutomaticDictionarySuggestionCountsDifferentMishearingsForSameCorrection() throws {
        let defaults = try self.makeSuggestionPolicyDefaults()
        let configuration = DictionarySuggestionPolicyConfig()
        let policy = AutomaticDictionarySuggestionPolicy(defaults: defaults, configuration: configuration)
        let now = Date(timeIntervalSince1970: 7000)

        XCTAssertFalse(policy.shouldShow(
            .init(heardText: "Barad", correctedText: "Barath"),
            requiredOccurrences: 2,
            now: now
        ))
        XCTAssertTrue(policy.shouldShow(
            .init(heardText: "Bharat", correctedText: "Barath"),
            requiredOccurrences: 2,
            now: now.addingTimeInterval(10)
        ))
    }

    func testAutomaticDictionarySuggestionIgnoreOnlySuppressesExactCorrection() throws {
        let defaults = try self.makeSuggestionPolicyDefaults()
        var configuration = DictionarySuggestionPolicyConfig()
        configuration.requiredOccurrences = 1
        let policy = AutomaticDictionarySuggestionPolicy(defaults: defaults, configuration: configuration)
        let ignored = AutomaticDictionaryCorrectionCandidate(heardText: "Barad", correctedText: "Barath")
        let alternative = AutomaticDictionaryCorrectionCandidate(heardText: "Bharat", correctedText: "Barath")
        let now = Date(timeIntervalSince1970: 8000)

        XCTAssertTrue(policy.shouldShow(ignored, now: now))
        policy.record(.ignored, for: ignored, now: now)
        XCTAssertFalse(policy.shouldShow(ignored, now: now.addingTimeInterval(10)))
        XCTAssertTrue(policy.shouldShow(alternative, now: now.addingTimeInterval(20)))
    }

    private func makeSuggestionPolicyDefaults() throws -> UserDefaults {
        let suiteName = "AutomaticDictionarySuggestionPolicyTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        return defaults
    }

    func testDictionaryTransferImport_rejectsInvalidReplacementTriggerType() {
        let json = """
        {
          "replacements": [
            {
              "from": 42,
              "to": "FluidVoice"
            }
          ]
        }
        """

        XCTAssertThrowsError(try DictionaryTransferService.shared.decode(Data(json.utf8)))
    }

    func testDictionaryTransferImport_acceptsParakeetVocabularyTermsFile() throws {
        let json = """
        {
          "alpha": 2.8,
          "terms": [
            {
              "text": "FluidVoice",
              "aliases": ["fluid voice"],
              "weight": 13.0
            },
            {
              "text": "GEMBA-E"
            }
          ]
        }
        """

        let document = try DictionaryTransferService.shared.decode(Data(json.utf8))
        let state = try DictionaryTransferService.importState(
            document: document,
            mode: .replace,
            currentReplacements: [],
            currentCustomWords: []
        )

        XCTAssertEqual(state.replacements.count, 0)
        XCTAssertEqual(state.customWords.map(\.text), ["FluidVoice", "GEMBA-E"])
        XCTAssertEqual(state.customWords.map(\.weight), [13.0, 10.0])
        XCTAssertEqual(state.customWords.map(\.aliases), [[], []])
    }

    func testDictionaryTransferImport_acceptsLocalAPICustomWordsResponse() throws {
        let json = """
        {
          "count": 2,
          "items": [
            {
              "text": "FluidVoice",
              "weight": 10.0,
              "aliases": ["fluid voice"]
            },
            {
              "text": "Barath"
            }
          ]
        }
        """

        let document = try DictionaryTransferService.shared.decode(Data(json.utf8))
        let state = try DictionaryTransferService.importState(
            document: document,
            mode: .replace,
            currentReplacements: [],
            currentCustomWords: []
        )

        XCTAssertEqual(state.replacements.count, 0)
        XCTAssertEqual(state.customWords.map(\.text), ["FluidVoice", "Barath"])
        XCTAssertEqual(state.customWords.map(\.weight), [10.0, 10.0])
        XCTAssertEqual(state.customWords.map(\.aliases), [[], []])
    }

    func testDictationEndToEnd_whisperTiny_transcribesFixture() async throws {
        // Arrange
        let modelDirectory = Self.modelDirectoryForRun()
        try FileManager.default.createDirectory(at: modelDirectory, withIntermediateDirectories: true)

        let provider = WhisperProvider(modelDirectory: modelDirectory, modelOverride: .whisperTiny, languageCodeOverride: "en")

        // Act
        try await provider.prepare()
        let samples = try AudioFixtureLoader.load16kMonoFloatSamples(named: "dictation_fixture", ext: "wav")
        let result = try await provider.transcribe(samples)

        // Assert
        let raw = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertFalse(raw.isEmpty, "Expected non-empty transcription text.")

        let normalized = Self.normalize(raw)
        XCTAssertTrue(normalized.contains("hello"), "Expected transcription to contain 'hello'. Got: \(raw)")
        XCTAssertTrue(normalized.contains("fluid"), "Expected transcription to contain 'fluid'. Got: \(raw)")
        XCTAssertTrue(
            normalized.contains("voice") || normalized.contains("fluidvoice") || normalized.contains("boys"),
            "Expected transcription to contain 'voice' (or a close variant like 'boys'). Got: \(raw)"
        )
    }

    func testWhisperProvider_legacyBinCacheDoesNotCountAsDownloadedOrDeletedByReadinessCheck() throws {
        let modelDirectory = Self.modelDirectoryForRun()
        try FileManager.default.createDirectory(at: modelDirectory, withIntermediateDirectories: true)

        let legacyURL = modelDirectory.appendingPathComponent("ggml-tiny.bin")
        try Data([0x01, 0x02, 0x03]).write(to: legacyURL)

        let provider = WhisperProvider(modelDirectory: modelDirectory, modelOverride: .whisperTiny)

        XCTAssertFalse(provider.modelsExistOnDisk())
        XCTAssertTrue(FileManager.default.fileExists(atPath: legacyURL.path))
    }

    func testWhisperProvider_readinessCheckDoesNotCreateMissingDirectory() {
        let modelDirectory = Self.modelDirectoryForRun()
        let provider = WhisperProvider(modelDirectory: modelDirectory, modelOverride: .whisperTiny)

        XCTAssertFalse(FileManager.default.fileExists(atPath: modelDirectory.path))
        XCTAssertFalse(provider.modelsExistOnDisk())
        XCTAssertFalse(FileManager.default.fileExists(atPath: modelDirectory.path))
    }

    func testWhisperProvider_ggufCacheReadinessDoesNotDeleteLegacyUntilExplicitClear() async throws {
        let modelDirectory = Self.modelDirectoryForRun()
        try FileManager.default.createDirectory(at: modelDirectory, withIntermediateDirectories: true)

        let model = SettingsStore.SpeechModel.whisperTiny
        let ggufFilename = try XCTUnwrap(model.whisperModelFile)
        let legacyFilename = try XCTUnwrap(model.legacyWhisperModelFile)
        let ggufURL = modelDirectory.appendingPathComponent(ggufFilename)
        let legacyURL = modelDirectory.appendingPathComponent(legacyFilename)
        try Self.createSparseFile(at: ggufURL, size: model.expectedDownloadBytes)
        try Data([0x01, 0x02, 0x03]).write(to: legacyURL)

        let provider = WhisperProvider(modelDirectory: modelDirectory, modelOverride: model)

        XCTAssertTrue(provider.modelsExistOnDisk())
        XCTAssertTrue(FileManager.default.fileExists(atPath: legacyURL.path))
        try await provider.clearCache()
        XCTAssertFalse(FileManager.default.fileExists(atPath: ggufURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacyURL.path))
    }

    func testAppPromptBinding_profileOverridesModeSelection() {
        self.withPromptSettingsRestored {
            let settings = SettingsStore.shared

            let global = SettingsStore.DictationPromptProfile(
                name: "Global Dictate",
                prompt: "Global dictate prompt",
                mode: .dictate
            )
            let mail = SettingsStore.DictationPromptProfile(
                name: "Mail Dictate",
                prompt: "Mail dictate prompt",
                mode: .dictate
            )

            settings.dictationPromptProfiles = [global, mail]
            settings.selectedDictationPromptID = global.id
            settings.appPromptBindings = [
                SettingsStore.AppPromptBinding(
                    mode: .dictate,
                    appBundleID: "com.apple.mail",
                    appName: "Mail",
                    promptID: mail.id
                ),
            ]

            let mailResolution = settings.promptResolution(for: .dictate, appBundleID: "com.apple.mail")
            XCTAssertEqual(mailResolution.source, .appBindingProfile)
            XCTAssertEqual(mailResolution.profile?.id, mail.id)

            let notesResolution = settings.promptResolution(for: .dictate, appBundleID: "com.apple.notes")
            XCTAssertEqual(notesResolution.source, .selectedProfile)
            XCTAssertEqual(notesResolution.profile?.id, global.id)
        }
    }

    func testAppPromptBinding_defaultFallbackIgnoresGlobalSelection() {
        self.withPromptSettingsRestored {
            let settings = SettingsStore.shared

            let global = SettingsStore.DictationPromptProfile(
                name: "Global Dictate",
                prompt: "Global dictate prompt",
                mode: .dictate
            )

            settings.dictationPromptProfiles = [global]
            settings.selectedDictationPromptID = global.id
            settings.appPromptBindings = [
                SettingsStore.AppPromptBinding(
                    mode: .dictate,
                    appBundleID: "com.apple.mail",
                    appName: "Mail",
                    promptID: nil
                ),
            ]

            let mailResolution = settings.promptResolution(for: .dictate, appBundleID: "com.apple.mail")
            XCTAssertEqual(mailResolution.source, .appBindingDefault)
            XCTAssertNil(mailResolution.profile)
            XCTAssertEqual(
                mailResolution.systemPrompt,
                SettingsStore.defaultSystemPromptText(for: .dictate)
            )

            let otherResolution = settings.promptResolution(for: .dictate, appBundleID: "com.apple.notes")
            XCTAssertEqual(otherResolution.source, .selectedProfile)
            XCTAssertEqual(otherResolution.profile?.id, global.id)
        }
    }

    func testEditPromptOffUsesBuiltInDefaultAndPausesOverrides() {
        self.withPromptSettingsRestored {
            let settings = SettingsStore.shared

            let global = SettingsStore.DictationPromptProfile(
                name: "Global Edit",
                prompt: "Global edit prompt",
                mode: .edit
            )
            let mail = SettingsStore.DictationPromptProfile(
                name: "Mail Edit",
                prompt: "Mail edit prompt",
                mode: .edit
            )

            settings.dictationPromptProfiles = [global, mail]
            settings.selectedEditPromptID = global.id
            settings.defaultEditPromptOverride = "Custom default edit prompt"
            settings.appPromptBindings = [
                SettingsStore.AppPromptBinding(
                    mode: .edit,
                    appBundleID: "com.apple.mail",
                    appName: "Mail",
                    promptID: mail.id
                ),
            ]

            settings.setPromptOff(true, for: .edit)

            let paused = settings.promptResolution(for: .edit, appBundleID: "com.apple.mail")
            XCTAssertEqual(paused.source, .builtInDefault)
            XCTAssertNil(paused.profile)
            XCTAssertNil(paused.appBinding)
            XCTAssertEqual(paused.systemPrompt, SettingsStore.defaultSystemPromptText(for: .edit))

            settings.setSelectedPromptID(global.id, for: .edit)

            XCTAssertFalse(settings.isPromptOff(for: .edit))
            XCTAssertEqual(settings.promptResolution(for: .edit, appBundleID: nil).profile?.id, global.id)
        }
    }

    func testAppPromptBindings_reconcileInvalidPromptAndLegacyMode() {
        self.withPromptSettingsRestored {
            let settings = SettingsStore.shared

            let editProfile = SettingsStore.DictationPromptProfile(
                name: "Edit",
                prompt: "Edit prompt",
                mode: .edit
            )
            settings.dictationPromptProfiles = [editProfile]
            settings.appPromptBindings = [
                SettingsStore.AppPromptBinding(
                    mode: .rewrite,
                    appBundleID: " COM.APPLE.SAFARI ",
                    appName: "Safari",
                    promptID: "missing-profile"
                ),
            ]

            settings.reconcilePromptStateAfterProfileChanges()

            guard let binding = settings.appPromptBindings.first else {
                XCTFail("Expected normalized app prompt binding")
                return
            }

            XCTAssertEqual(binding.mode, .edit)
            XCTAssertEqual(binding.appBundleID, "com.apple.safari")
            XCTAssertNil(binding.promptID)
        }
    }

    func testLegacyBlockedPromptPlaceholderIsRemoved() {
        self.withPromptSettingsRestored {
            let settings = SettingsStore.shared

            let blocked = SettingsStore.DictationPromptProfile(
                name: "Blocked",
                prompt: "Blocked prompt",
                mode: .dictate
            )
            let real = SettingsStore.DictationPromptProfile(
                name: "Keep Me",
                prompt: "Real user prompt",
                mode: .dictate
            )

            settings.dictationPromptProfiles = [blocked, real]
            settings.selectedDictationPromptID = blocked.id
            settings.appPromptBindings = [
                SettingsStore.AppPromptBinding(
                    mode: .dictate,
                    appBundleID: "com.apple.notes",
                    appName: "Notes",
                    promptID: blocked.id
                ),
            ]

            settings.reconcilePromptStateAfterProfileChanges()

            XCTAssertEqual(settings.dictationPromptProfiles.map(\.id), [real.id])
            XCTAssertNil(settings.selectedDictationPromptID)
            XCTAssertEqual(settings.appPromptBindings.first?.promptID, nil)
        }
    }

    func testCustomProviderSettingsRoundTripThroughSettingsStore() {
        self.withProviderSettingsRestored {
            let settings = SettingsStore.shared
            let provider = SettingsStore.SavedProvider(
                id: "custom-provider-test",
                name: "Issue299 Temp",
                baseURL: "http://10.0.0.138:1234/v1",
                models: ["google/gemma-4-e4b"]
            )
            let providerKey = "custom:\(provider.id)"

            settings.savedProviders = [provider]
            settings.availableModelsByProvider = [providerKey: provider.models]
            settings.selectedModelByProvider = [providerKey: provider.models[0]]
            settings.selectedProviderID = provider.id

            XCTAssertEqual(settings.selectedProviderID, provider.id)
            XCTAssertEqual(settings.savedProviders, [provider])
            XCTAssertEqual(settings.availableModelsByProvider[providerKey], provider.models)
            XCTAssertEqual(settings.selectedModelByProvider[providerKey], provider.models[0])
        }
    }

    func testUnavailableSelectedProviderClearsSelection() {
        self.withProviderSettingsRestored {
            let settings = SettingsStore.shared

            settings.savedProviders = []
            settings.selectedProviderID = "removed-provider"

            XCTAssertEqual(settings.selectedProviderID, "")
        }
    }

    func testRetiredAppleIntelligenceStateIsPurgedWithoutSelectingAFallbackProvider() {
        self.withRestoredDefaults(
            keys: [
                self.selectedProviderIDKey,
                self.selectedAIModelKey,
                self.availableModelsByProviderKey,
                self.selectedModelByProviderKey,
                self.verifiedProviderFingerprintsKey,
                self.commandModeSelectedProviderIDKey,
                self.commandModeSelectedModelKey,
                self.rewriteModeSelectedProviderIDKey,
                self.rewriteModeSelectedModelKey,
                self.dictationPromptConfigurationsKey,
            ]
        ) {
            let settings = SettingsStore.shared
            let shortcut = HotkeyShortcut(keyCode: 1, modifierFlags: [.command])
            settings.selectedProviderID = "apple-intelligence"
            settings.selectedModel = "System Model"
            settings.availableModelsByProvider = ["apple-intelligence": ["System Model"]]
            settings.selectedModelByProvider = ["apple-intelligence": "System Model"]
            settings.verifiedProviderFingerprints = ["apple-intelligence": "apple-intelligence"]
            settings.commandModeSelectedProviderID = "apple-intelligence-disabled"
            settings.commandModeSelectedModel = "System Model"
            settings.rewriteModeSelectedProviderID = "apple-intelligence"
            settings.rewriteModeSelectedModel = "System Model"
            settings.dictationPromptConfigurations = [
                "__default__": SettingsStore.DictationPromptConfiguration(
                    shortcut: shortcut,
                    providerID: "apple-intelligence",
                    modelName: "System Model"
                ),
            ]

            settings.purgeRetiredAppleIntelligenceState()
            settings.purgeRetiredAppleIntelligenceState()

            XCTAssertEqual(settings.selectedProviderID, "")
            XCTAssertNil(settings.selectedModel)
            XCTAssertEqual(settings.commandModeSelectedProviderID, "")
            XCTAssertNil(settings.commandModeSelectedModel)
            settings.commandModeSelectedProviderID = "apple-intelligence"
            settings.commandModeSelectedModel = "System Language Model"
            settings.purgeRetiredAppleIntelligenceState()
            XCTAssertEqual(settings.commandModeSelectedProviderID, "apple-intelligence")
            XCTAssertEqual(settings.commandModeSelectedModel, "System Language Model")
            XCTAssertEqual(settings.rewriteModeSelectedProviderID, "")
            XCTAssertNil(settings.rewriteModeSelectedModel)
            XCTAssertNil(settings.availableModelsByProvider["apple-intelligence"])
            XCTAssertNil(settings.selectedModelByProvider["apple-intelligence"])
            XCTAssertNil(settings.verifiedProviderFingerprints["apple-intelligence"])
            XCTAssertEqual(settings.dictationPromptConfigurations["__default__"]?.shortcut, shortcut)
            XCTAssertEqual(settings.dictationPromptConfigurations["__default__"]?.providerID, "")
            XCTAssertEqual(settings.dictationPromptConfigurations["__default__"]?.modelName, "")
            XCTAssertFalse(DictationAIPostProcessingGate.isProviderConfigured())
        }
    }

    func testDictationProviderRouteUsesPromptConfigurationWithoutMutatingGlobalSelection() {
        self.withRestoredDefaults(
            keys: [
                self.selectedProviderIDKey,
                self.selectedModelByProviderKey,
                self.verifiedProviderFingerprintsKey,
                self.dictationPromptConfigurationsKey,
                self.dictationPromptOffKey,
                self.selectedDictationPromptIDKey,
            ]
        ) {
            let settings = SettingsStore.shared
            settings.selectedProviderID = "openai"
            settings.selectedModelByProvider = ["openai": "gpt-4.1", "ollama": "test-local-model"]
            settings.verifiedProviderFingerprints = [
                "ollama": DictationAIPostProcessingGate.providerFingerprint(
                    baseURL: ModelRepository.shared.defaultBaseURL(for: "ollama"),
                    apiKey: ""
                ) ?? "",
            ]
            settings.setDictationPromptSelection(.default, for: .primary)
            settings.setDictationPromptConfiguration(
                SettingsStore.DictationPromptConfiguration(
                    providerID: "ollama",
                    modelName: "test-local-model"
                ),
                for: .default
            )

            let route = DictationProviderRoute.resolve(settings: settings, dictationSlot: .primary)

            XCTAssertEqual(route.providerID, "ollama")
            XCTAssertEqual(route.providerKey, "ollama")
            XCTAssertEqual(route.model, "test-local-model")
            XCTAssertEqual(settings.selectedProviderID, "openai")
            XCTAssertEqual(settings.selectedModelByProvider["openai"], "gpt-4.1")

            XCTAssertTrue(DictationAIPostProcessingGate.isConfigured(for: .primary))
            XCTAssertEqual(settings.selectedProviderID, "openai")
        }
    }

    func testPromptTestConfigurationUsesDraftProviderInsteadOfGlobalProvider() {
        self.withRestoredDefaults(keys: [self.selectedProviderIDKey, self.verifiedProviderFingerprintsKey]) {
            let settings = SettingsStore.shared
            let baseURL = ModelRepository.shared.defaultBaseURL(for: "ollama")
            settings.selectedProviderID = PrivateAIProviderFeature.shared.providerID
            settings.verifiedProviderFingerprints = [
                "ollama": DictationAIPostProcessingGate.providerFingerprint(baseURL: baseURL, apiKey: "") ?? "",
            ]

            XCTAssertTrue(
                DictationAIPostProcessingGate.isProviderConfigured(
                    providerID: "ollama",
                    model: "draft-model"
                )
            )
            XCTAssertFalse(
                DictationAIPostProcessingGate.isProviderConfigured(
                    providerID: "openai",
                    model: "draft-model"
                )
            )
        }
    }

    func testActivePromptTestTracksDraftProviderChanges() {
        let coordinator = DictationPromptTestCoordinator.shared
        defer { coordinator.deactivate() }
        coordinator.activate(draftPromptText: "Polish", providerID: "ollama", model: "first")

        coordinator.updateDraftConfiguration(providerID: "openai", model: "second")

        XCTAssertEqual(coordinator.draftProviderID, "openai")
        XCTAssertEqual(coordinator.draftModel, "second")
    }

    func testLMStudioCleanupRouteIsIndependentOfFluidIntelligenceProviderState() {
        self.withRestoredDefaults(
            keys: [
                self.selectedProviderIDKey,
                self.selectedModelByProviderKey,
                self.verifiedProviderFingerprintsKey,
                self.dictationPromptConfigurationsKey,
                self.dictationPromptOffKey,
                self.selectedDictationPromptIDKey,
            ]
        ) {
            let settings = SettingsStore.shared
            let lmStudioModel = "local-cleanup-model"
            let globalProviderID = PrivateFeatures.privateAIProvider
                ? PrivateAIProviderFeature.shared.providerID
                : "openai"
            settings.selectedProviderID = globalProviderID
            settings.selectedModelByProvider = [
                globalProviderID: PrivateFeatures.privateAIProvider
                    ? PrivateAIIntegrationService.configuredModelID
                    : "gpt-4.1",
                "lmstudio": lmStudioModel,
            ]
            settings.setDictationPromptSelection(.default, for: .primary)
            settings.setDictationPromptConfiguration(
                SettingsStore.DictationPromptConfiguration(
                    providerID: "lmstudio",
                    modelName: lmStudioModel
                ),
                for: .default
            )
            settings.verifiedProviderFingerprints = [:]

            let route = DictationProviderRoute.resolve(settings: settings, dictationSlot: .primary)

            XCTAssertEqual(route.providerID, "lmstudio")
            XCTAssertEqual(route.model, lmStudioModel)
            XCTAssertFalse(route.usesPrivateAI)
            XCTAssertFalse(DictationAIPostProcessingGate.isConfigured(for: .primary))

            settings.verifiedProviderFingerprints = [
                "lmstudio": DictationAIPostProcessingGate.providerFingerprint(
                    baseURL: route.baseURL,
                    apiKey: route.apiKey
                ) ?? "",
            ]

            XCTAssertTrue(DictationAIPostProcessingGate.isConfigured(for: .primary))
            XCTAssertEqual(settings.selectedProviderID, globalProviderID)
        }
    }

    func testExternalCleanupDoesNotInheritFluidIntelligenceProvider() {
        XCTAssertEqual(
            DictationProviderRoute.externalFallbackProviderID(
                from: PrivateAIProviderFeature.shared.providerID
            ),
            ""
        )
        XCTAssertEqual(
            DictationProviderRoute.externalFallbackProviderID(from: "lmstudio"),
            "lmstudio"
        )
    }

    func testResettingDefaultCleanupConfigurationRemovesStaleProviderAndModel() {
        self.withRestoredDefaults(keys: [self.dictationPromptConfigurationsKey]) {
            let settings = SettingsStore.shared
            settings.setDictationPromptConfiguration(
                SettingsStore.DictationPromptConfiguration(
                    shortcut: HotkeyShortcut(keyCode: 3, modifierFlags: [.option]),
                    providerID: "lmstudio",
                    modelName: "removed-model"
                ),
                for: .default
            )

            settings.removeDictationPromptConfiguration(for: .default)

            XCTAssertEqual(
                settings.dictationPromptConfiguration(for: .default),
                SettingsStore.DictationPromptConfiguration()
            )
        }
    }

    func testDictationProviderRouteReturnsEmptyRouteForUnverifiedPrivateAI() {
        self.withPromptAndProviderSettingsRestored {
            let settings = SettingsStore.shared
            settings.verifiedProviderFingerprints = [:]

            let route = DictationProviderRoute.privateAIRoute(settings: settings)

            XCTAssertEqual(
                route,
                DictationProviderRoute(providerID: "", providerKey: "", baseURL: "", model: "", apiKey: "")
            )
            XCTAssertFalse(route.usesPrivateAI)
        }
    }

    func testDictationProviderRouteUsesAppBoundPromptConfiguration() {
        self.withRestoredDefaults(
            keys: [
                self.dictationPromptProfilesKey,
                self.appPromptBindingsKey,
                self.dictationPromptRoutingScopeKey,
                self.selectedProviderIDKey,
                self.selectedModelByProviderKey,
                self.verifiedProviderFingerprintsKey,
                self.dictationPromptConfigurationsKey,
                self.dictationPromptOffKey,
                self.selectedDictationPromptIDKey,
            ]
        ) {
            let settings = SettingsStore.shared
            let appBundleID = "com.example.editor"
            let profile = SettingsStore.DictationPromptProfile(
                name: "Editor",
                prompt: "Clean up text for this editor.",
                mode: .dictate
            )
            settings.dictationPromptProfiles = [profile]
            settings.appPromptBindings = [
                SettingsStore.AppPromptBinding(
                    mode: .dictate,
                    appBundleID: appBundleID,
                    appName: "Editor",
                    promptID: profile.id
                ),
            ]
            settings.dictationPromptRoutingScope = .allApps
            settings.selectedProviderID = "openai"
            settings.selectedModelByProvider = ["openai": "gpt-4.1", "ollama": "editor-model"]
            settings.verifiedProviderFingerprints = [
                "ollama": DictationAIPostProcessingGate.providerFingerprint(
                    baseURL: ModelRepository.shared.defaultBaseURL(for: "ollama"),
                    apiKey: ""
                ) ?? "",
            ]
            settings.setDictationPromptSelection(.default, for: .primary)
            settings.setDictationPromptConfiguration(
                SettingsStore.DictationPromptConfiguration(
                    providerID: "openai",
                    modelName: "gpt-4.1"
                ),
                for: .default
            )
            settings.setDictationPromptConfiguration(
                SettingsStore.DictationPromptConfiguration(
                    providerID: "ollama",
                    modelName: "editor-model"
                ),
                for: .profile(profile.id)
            )

            let route = DictationProviderRoute.resolve(
                settings: settings,
                dictationSlot: .primary,
                appBundleID: appBundleID
            )

            XCTAssertEqual(route.providerID, "ollama")
            XCTAssertEqual(route.model, "editor-model")
            XCTAssertEqual(settings.selectedProviderID, "openai")
            XCTAssertTrue(DictationAIPostProcessingGate.isConfigured(for: .primary, appBundleID: appBundleID))
        }
    }

    func testFluidIntelligenceSelectionSupportsAppOverride() {
        XCTAssertTrue(SettingsStore.dictationSelectionSupportsAppOverride(.privateAI))
        XCTAssertTrue(SettingsStore.dictationSelectionSupportsAppOverride(.default))
        XCTAssertFalse(SettingsStore.dictationSelectionSupportsAppOverride(.profile("global")))
        XCTAssertFalse(SettingsStore.dictationSelectionSupportsAppOverride(.off))
    }

    func testPostProcessingRouteUsesGlobalProviderWithoutAppContext() {
        self.withRestoredDefaults(
            keys: [
                self.dictationPromptRoutingScopeKey,
                self.selectedProviderIDKey,
                self.selectedModelByProviderKey,
                self.dictationPromptOffKey,
                self.selectedDictationPromptIDKey,
            ]
        ) {
            let settings = SettingsStore.shared
            settings.dictationPromptRoutingScope = .selectedAppsOnly
            settings.selectedProviderID = "openai"
            settings.selectedModelByProvider = ["openai": "gpt-4.1"]
            settings.setDictationPromptSelection(.default, for: .primary)

            let route = DictationProviderRoute.resolveForPostProcessing(
                settings: settings,
                dictationSlot: .primary
            )

            XCTAssertEqual(route.providerID, "openai")
            XCTAssertEqual(route.model, "gpt-4.1")
        }
    }

    func testEditModelResolutionPreservesConfiguredLocalProviderModel() {
        self.withRestoredDefaults(
            keys: [
                self.savedProvidersKey,
                self.availableModelsByProviderKey,
                self.selectedModelByProviderKey,
                self.selectedProviderIDKey,
                self.rewriteModeLinkedToGlobalKey,
                self.rewriteModeSelectedProviderIDKey,
                self.rewriteModeSelectedModelKey,
                self.commandModeLinkedToGlobalKey,
            ]
        ) {
            let settings = SettingsStore.shared
            settings.commandModeLinkedToGlobal = false
            settings.rewriteModeLinkedToGlobal = false
            settings.rewriteModeSelectedProviderID = "lmstudio"
            settings.rewriteModeSelectedModel = "local-edit-model"
            settings.selectedProviderID = "lmstudio"
            settings.availableModelsByProvider = ["lmstudio": ["local-edit-model"]]
            settings.selectedModelByProvider = ["lmstudio": "dictation-model"]

            XCTAssertEqual(settings.availableModels(for: "lmstudio", task: .edit), ["local-edit-model"])
            XCTAssertEqual(settings.effectiveRewriteModeProviderID, "lmstudio")
            XCTAssertEqual(settings.effectiveRewriteModeSelectedModel, "local-edit-model")
            settings.selectedProviderID = "openai"
            XCTAssertEqual(settings.effectiveRewriteModeProviderID, "lmstudio")
            XCTAssertEqual(settings.effectiveRewriteModeSelectedModel, "local-edit-model")
        }
    }

    func testBasicDictationDoesNotClearTheLegacyEditProviderOnMigration() {
        self.withRestoredDefaults(
            keys: [
                self.availableModelsByProviderKey,
                self.rewriteModeLinkedToGlobalKey,
                self.rewriteModeSelectedProviderIDKey,
                self.rewriteModeSelectedModelKey,
                self.dictationPromptOffKey,
                self.selectedDictationPromptIDKey,
            ]
        ) {
            let settings = SettingsStore.shared
            settings.setDictationPromptSelection(.off, for: .primary)
            settings.rewriteModeLinkedToGlobal = true
            settings.rewriteModeSelectedProviderID = "lmstudio"
            settings.rewriteModeSelectedModel = "local-edit-model"
            settings.availableModelsByProvider = ["lmstudio": ["local-edit-model"]]
            settings.makeEditModeIndependentIfNeeded()
            XCTAssertFalse(settings.rewriteModeLinkedToGlobal)
            XCTAssertEqual(settings.effectiveRewriteModeProviderID, "lmstudio")
            XCTAssertEqual(settings.effectiveRewriteModeSelectedModel, "local-edit-model")
            XCTAssertEqual(settings.dictationPromptSelection(for: .primary), .off)
        }
    }

    func testEditAnalyticsReportsResolvedEditModel() {
        self.withRestoredDefaults(
            keys: [
                self.availableModelsByProviderKey,
                self.rewriteModeLinkedToGlobalKey,
                self.rewriteModeSelectedProviderIDKey,
                self.rewriteModeSelectedModelKey,
            ]
        ) {
            let settings = SettingsStore.shared
            settings.rewriteModeLinkedToGlobal = false
            settings.rewriteModeSelectedProviderID = "ollama"
            settings.availableModelsByProvider = ["ollama": ["edit-model", "other-model"]]
            settings.rewriteModeSelectedModel = "edit-model"

            XCTAssertEqual(settings.effectiveRewriteModeSelectedModel, "edit-model")
            XCTAssertEqual(
                settings.analyticsAIModelDescriptor(for: .edit),
                AnalyticsModelDescriptor(provider: "ollama", model: "edit-model")
            )
        }
    }

    func testPrivateAIProviderDictationPromptSelection_allowsOffAndRestoresNonFluidPrompt() {
        self.withPromptAndProviderSettingsRestored {
            let settings = SettingsStore.shared
            let custom = SettingsStore.DictationPromptProfile(
                name: "Custom Dictate",
                prompt: "Use the custom prompt",
                mode: .dictate
            )
            settings.dictationPromptProfiles = [custom]
            settings.selectedModelByProvider = [
                "openai": "gpt-4.1",
                PrivateAIProviderFeature.shared.providerID: PrivateAIProviderFeature.shared.providerID,
            ]
            settings.selectedProviderID = "openai"
            settings.setDictationPromptSelection(.profile(custom.id))

            XCTAssertEqual(settings.dictationPromptSelection(for: .primary), .profile(custom.id))

            settings.selectedProviderID = PrivateAIProviderFeature.shared.providerID
            XCTAssertEqual(settings.dictationPromptSelection(for: .primary), .profile(custom.id))

            settings.setDictationPromptSelection(.off)
            XCTAssertEqual(settings.dictationPromptSelection(for: .primary), .off)

            settings.selectedProviderID = "openai"
            XCTAssertEqual(settings.dictationPromptSelection(for: .primary), .off)

            settings.setDictationPromptSelection(.profile(custom.id))
            XCTAssertEqual(settings.dictationPromptSelection(for: .primary), .profile(custom.id))
        }
    }

    func testPrivateAIProviderSelectionDoesNotOverrideCleanupStyle() {
        self.withPromptAndProviderSettingsRestored {
            let settings = SettingsStore.shared
            let custom = SettingsStore.DictationPromptProfile(
                name: "Custom Dictate",
                prompt: "Use the custom prompt",
                mode: .dictate
            )
            settings.dictationPromptProfiles = [custom]
            settings.selectedModelByProvider = [
                "openai": "gpt-4.1",
                PrivateAIProviderFeature.shared.providerID: PrivateAIProviderFeature.shared.providerID,
            ]

            settings.selectedProviderID = PrivateAIProviderFeature.shared.providerID
            settings.setDictationPromptSelection(.default)
            XCTAssertEqual(settings.dictationPromptSelection(for: .primary), .default)

            settings.setDictationPromptSelection(.profile(custom.id))
            XCTAssertEqual(settings.dictationPromptSelection(for: .primary), .profile(custom.id))

            settings.setDictationPromptSelection(.off)
            XCTAssertEqual(settings.dictationPromptSelection(for: .primary), .off)
            XCTAssertEqual(settings.dictationPromptDisplayName(for: .primary, appBundleID: nil), "Basic")

            settings.selectedProviderID = "openai"
            settings.setDictationPromptSelection(.profile(custom.id))
            XCTAssertEqual(settings.dictationPromptSelection(for: .primary), .profile(custom.id))
        }
    }

    func testPrivateAIVerificationStateDoesNotReplaceExternalCleanupRoute() {
        self.withPromptAndProviderSettingsRestored {
            let settings = SettingsStore.shared
            let privateProviderID = PrivateAIProviderFeature.shared.providerID
            let privateModelID = PrivateAIProviderFeature.shared.defaultModelID
            settings.selectedProviderID = "openai"
            settings.selectedModelByProvider = [
                "openai": "gpt-4.1",
                privateProviderID: privateModelID,
            ]
            settings.verifiedProviderFingerprints = [
                privateProviderID: "private-model-fingerprint",
            ]
            settings.verifiedPrivateAIModelFingerprints = [
                privateModelID: "private-model-fingerprint",
            ]
            settings.setDictationPromptSelection(.default)

            let route = DictationProviderRoute.resolveForPostProcessing(
                settings: settings,
                dictationSlot: .primary
            )

            XCTAssertEqual(settings.selectedProviderID, "openai")
            XCTAssertEqual(route.providerID, "openai")
            XCTAssertEqual(route.model, "gpt-4.1")
        }
    }

    func testOpeningProviderConfigurationDoesNotChangeDefaultProvider() {
        self.withRestoredDefaults(keys: [self.selectedProviderIDKey]) {
            let settings = SettingsStore.shared
            settings.selectedProviderID = "openai"
            let viewModel = AIEnhancementSettingsViewModel(
                settings: settings,
                menuBarManager: MenuBarManager(),
                promptTest: .shared
            )

            viewModel.configureProvider("lmstudio")
            viewModel.saveSavedProviders()
            viewModel.cachedVerifiedProviderItems = [
                .init(id: "openai", name: "OpenAI", isBuiltIn: true),
                .init(id: "lmstudio", name: "LM Studio", isBuiltIn: true),
            ]

            XCTAssertEqual(viewModel.selectedProviderID, "lmstudio")
            XCTAssertEqual(settings.selectedProviderID, "openai")
            XCTAssertEqual(viewModel.defaultVerifiedPromptProviderID(), "openai")

            viewModel.finishConfiguringProvider()
            XCTAssertEqual(viewModel.selectedProviderID, "openai")
            XCTAssertEqual(settings.selectedProviderID, "openai")
        }
    }

    func testLegacyFluidIntelligenceDefaultUsesPrivateRouteOnlyWithoutExplicitConfiguration() {
        let providerID = PrivateAIProviderFeature.shared.providerID

        XCTAssertTrue(
            DictationProviderRoute.shouldUseLegacyPrivateAIRoute(
                selectedProviderID: providerID,
                configuredProviderID: "",
                configuredModel: ""
            )
        )
        XCTAssertFalse(
            DictationProviderRoute.shouldUseLegacyPrivateAIRoute(
                selectedProviderID: providerID,
                configuredProviderID: "lmstudio",
                configuredModel: "local-model"
            )
        )
        XCTAssertTrue(
            DictationProviderRoute.allowsPrivateAIRoute(
                selection: .default,
                selectedProviderID: providerID
            )
        )
        XCTAssertFalse(
            DictationProviderRoute.allowsPrivateAIRoute(
                selection: .profile("external"),
                selectedProviderID: providerID
            )
        )
    }

    func testExplicitExternalStyleDoesNotUseLegacyFluidIntelligenceRoute() {
        self.withPromptAndProviderSettingsRestored {
            let settings = SettingsStore.shared
            let profile = SettingsStore.DictationPromptProfile(
                name: "External",
                prompt: "Polish this",
                mode: .dictate
            )
            settings.dictationPromptProfiles = [profile]
            settings.selectedProviderID = PrivateAIProviderFeature.shared.providerID
            settings.setDictationPromptSelection(.profile(profile.id))

            let route = DictationProviderRoute.resolve(
                settings: settings,
                dictationSlot: .primary
            )

            XCTAssertFalse(route.usesPrivateAI)
            XCTAssertTrue(route.providerID.isEmpty)
        }
    }

    func testAppDefaultOverrideDoesNotUseLegacyFluidIntelligenceRoute() {
        self.withPromptAndProviderSettingsRestored {
            let settings = SettingsStore.shared
            let appBundleID = "com.example.editor"
            settings.appPromptBindings = [
                SettingsStore.AppPromptBinding(
                    mode: .dictate,
                    appBundleID: appBundleID,
                    appName: "Editor",
                    promptID: nil
                ),
            ]
            settings.selectedProviderID = PrivateAIProviderFeature.shared.providerID
            settings.setDictationPromptSelection(.default)

            let route = DictationProviderRoute.resolve(
                settings: settings,
                dictationSlot: .primary,
                appBundleID: appBundleID
            )

            XCTAssertFalse(route.usesPrivateAI)
            XCTAssertTrue(route.providerID.isEmpty)
        }
    }

    func testCreatingAndDeletingProviderDraftPreservesDefaultProvider() async {
        await self.withProviderSettingsRestoredAsync {
            let settings = SettingsStore.shared
            settings.selectedProviderID = "openai"
            let viewModel = AIEnhancementSettingsViewModel(
                settings: settings,
                menuBarManager: MenuBarManager(),
                promptTest: .shared
            )

            XCTAssertNotNil(viewModel.createDraftProvider(named: "Draft"))
            XCTAssertEqual(settings.selectedProviderID, "openai")

            await viewModel.deleteCurrentProvider()
            XCTAssertEqual(viewModel.selectedProviderID, "openai")
            XCTAssertEqual(settings.selectedProviderID, "openai")
        }
    }

    func testPrivateAIProviderPrefixKVCache_respectsCapabilityAndPersistsToggle() {
        self.withRestoredDefaults(keys: [self.privateAIPrefixKVCacheEnabledKey]) {
            let settings = SettingsStore.shared

            XCTAssertEqual(settings.privateAIPrefixKVCacheEnabled, PrivateAIProviderFeature.shared.supportsPrefixCache)

            settings.privateAIPrefixKVCacheEnabled = false
            XCTAssertFalse(settings.privateAIPrefixKVCacheEnabled)

            settings.privateAIPrefixKVCacheEnabled = true
            XCTAssertEqual(settings.privateAIPrefixKVCacheEnabled, PrivateAIProviderFeature.shared.supportsPrefixCache)
            XCTAssertEqual(UserDefaults.standard.bool(forKey: self.privateAIPrefixKVCacheEnabledKey), true)
        }
    }

    func testPrivateAIProviderBoost_respectsCapabilityAndPersistsToggle() {
        self.withRestoredDefaults(keys: [self.privateAIBoostEnabledKey]) {
            let settings = SettingsStore.shared

            XCTAssertEqual(settings.privateAIBoostEnabled, PrivateAIProviderFeature.shared.supportsBoost)

            settings.privateAIBoostEnabled = false
            XCTAssertFalse(settings.privateAIBoostEnabled)

            settings.privateAIBoostEnabled = true
            XCTAssertEqual(settings.privateAIBoostEnabled, PrivateAIProviderFeature.shared.supportsBoost)
            XCTAssertEqual(UserDefaults.standard.bool(forKey: self.privateAIBoostEnabledKey), true)
        }
    }

    func testPrivateAIProviderContextTokenLimit_defaultsPersistsAndClamps() {
        self.withRestoredDefaults(keys: [self.privateAIContextTokenLimitKey, self.privateAIContextDefaultMigratedTo4KKey]) {
            let settings = SettingsStore.shared
            UserDefaults.standard.removeObject(forKey: self.privateAIContextTokenLimitKey)
            UserDefaults.standard.removeObject(forKey: self.privateAIContextDefaultMigratedTo4KKey)

            XCTAssertEqual(settings.privateAIContextTokenLimit, 4096)

            settings.privateAIContextTokenLimit = 4096
            XCTAssertEqual(settings.privateAIContextTokenLimit, 4096)

            settings.privateAIContextTokenLimit = 1024
            XCTAssertEqual(settings.privateAIContextTokenLimit, 2048)

            settings.privateAIContextTokenLimit = 16_384
            XCTAssertEqual(settings.privateAIContextTokenLimit, 8192)
        }
    }

    func testPrivateAIProviderLocalRuntimeOnlyHandlesPrivateModels() {
        self.withRestoredDefaults(keys: [self.privateAILocalModelPathKey]) {
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("FluidVoice-PrivateAI-\(UUID().uuidString).gguf")
            XCTAssertTrue(FileManager.default.createFile(atPath: tempURL.path, contents: Data(), attributes: nil))
            defer { try? FileManager.default.removeItem(at: tempURL) }

            UserDefaults.standard.set(tempURL.path, forKey: self.privateAILocalModelPathKey)

            XCTAssertFalse(PrivateAIIntegrationService.shouldHandleDictation(model: "gpt-4.1"))
            XCTAssertEqual(
                PrivateAIIntegrationService.shouldHandleDictation(model: PrivateAIProviderFeature.shared.providerID),
                PrivateFeatures.privateAIProvider
            )
        }
    }

    func testPrivateAIProviderLocalRuntimeDoesNotConfigureNonFluidProvider() {
        self.withRestoredDefaults(
            keys: [
                self.privateAILocalModelPathKey,
                self.selectedProviderIDKey,
                self.selectedModelByProviderKey,
                self.verifiedProviderFingerprintsKey,
                self.selectedDictationPromptIDKey,
                self.dictationPromptOffKey,
            ]
        ) {
            let settings = SettingsStore.shared
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("FluidVoice-PrivateAI-\(UUID().uuidString).gguf")
            XCTAssertTrue(FileManager.default.createFile(atPath: tempURL.path, contents: Data(), attributes: nil))
            defer { try? FileManager.default.removeItem(at: tempURL) }

            UserDefaults.standard.set(tempURL.path, forKey: self.privateAILocalModelPathKey)
            settings.selectedProviderID = "openai"
            settings.selectedModelByProvider = ["openai": "gpt-4.1"]
            settings.verifiedProviderFingerprints = [:]
            settings.setDictationPromptSelection(.default)

            XCTAssertFalse(DictationAIPostProcessingGate.isConfigured(for: .primary, appBundleID: nil))
        }
    }

    func testPrivateAIProviderDoesNotConfigureCommandMode() {
        guard PrivateFeatures.privateAIProvider else { return }

        self.withRestoredDefaults(
            keys: [
                self.selectedProviderIDKey,
                self.commandModeLinkedToGlobalKey,
                self.commandModeSelectedProviderIDKey,
                self.commandModeSelectedModelKey,
            ]
        ) {
            let settings = SettingsStore.shared
            settings.selectedProviderID = PrivateAIProviderFeature.shared.providerID
            settings.commandModeLinkedToGlobal = true
            settings.commandModeSelectedProviderID = PrivateAIProviderFeature.shared.providerID
            settings.commandModeSelectedModel = PrivateAIProviderFeature.shared.providerID

            XCTAssertEqual(settings.effectiveCommandModeProviderID, "")
            XCTAssertEqual(settings.commandModeReadinessIssue, AppLocalization.format("%@ for Command Mode is coming soon. Choose a model from a verified chat provider.", PrivateAIProviderFeature.displayName))
            XCTAssertFalse(settings.isCommandModeProviderVerified(PrivateAIProviderFeature.shared.providerID))
        }
    }

    func testRollbackBackupsPreferFilenameTimestampOverModificationDate() {
        let firstBackupWithNewestModificationDate = URL(
            fileURLWithPath: "/tmp/FluidVoice-1.5.11-beta.1-100.app"
        )
        let secondBackup = URL(
            fileURLWithPath: "/tmp/FluidVoice-1.5.11-beta.2-150.app"
        )
        let thirdBackup = URL(
            fileURLWithPath: "/tmp/FluidVoice-1.5.11-beta.3-rollback-200.app"
        )
        let fourthBackupWithOldestModificationDate = URL(
            fileURLWithPath: "/tmp/FluidVoice-1.5.11-beta.4-rollback-300.app"
        )
        let modificationDates = [
            firstBackupWithNewestModificationDate: Date(timeIntervalSince1970: 500),
            secondBackup: Date(timeIntervalSince1970: 300),
            thirdBackup: Date(timeIntervalSince1970: 50),
            fourthBackupWithOldestModificationDate: Date(timeIntervalSince1970: 10),
        ]

        let sorted = SimpleUpdater.sortedRollbackBackups(
            [
                firstBackupWithNewestModificationDate,
                secondBackup,
                thirdBackup,
                fourthBackupWithOldestModificationDate,
            ]
        ) { url in
            modificationDates[url]
        }

        XCTAssertEqual(
            sorted,
            [
                fourthBackupWithOldestModificationDate,
                thirdBackup,
                secondBackup,
                firstBackupWithNewestModificationDate,
            ]
        )
    }

    func testRollbackVersionIgnoresCurrentAppVersion() {
        XCTAssertFalse(SimpleUpdater.isRollbackVersion("1.5.11-beta.3", differentFrom: "1.5.11-beta.3"))
        XCTAssertTrue(SimpleUpdater.isRollbackVersion("1.5.11-beta.2", differentFrom: "1.5.11-beta.3"))
        XCTAssertFalse(SimpleUpdater.isRollbackVersion(nil, differentFrom: "1.5.11-beta.3"))
    }

    // MARK: - Model download HTML/markup rejection (#353)

    func testLooksLikeHTML_rejectsMarkupVariants() {
        // A proxy/block page or stand-in markup document must be rejected regardless of
        // which markup token it opens with — not just <!doctype / <html.
        let rejected = [
            "<!DOCTYPE html><html lang=\"en\"><head></head></html>",
            "<html><body>Blocked by corporate proxy</body></html>",
            "<script>window.location='https://proxy'</script>",
            "<head><title>Access Denied</title></head>",
            "<body>Forbidden</body>",
            "<meta http-equiv=\"refresh\" content=\"0\">",
            "<!-- corporate gateway notice -->",
            "<?xml version=\"1.0\" encoding=\"UTF-8\"?><error>blocked</error>",
            "</html>",
            "<!doctype HTML PUBLIC \"-//W3C//DTD HTML 4.01//EN\">",
        ]
        for markup in rejected {
            XCTAssertTrue(
                HuggingFaceModelDownloader.looksLikeHTML(Data(markup.utf8)),
                "Expected markup to be rejected: \(markup)"
            )
        }
    }

    func testLooksLikeHTML_rejectsLeadingWhitespaceAndBOMVariants() {
        let bom: [UInt8] = [0xef, 0xbb, 0xbf]

        // Leading ASCII whitespace before the markup token.
        XCTAssertTrue(HuggingFaceModelDownloader.looksLikeHTML(Data("   \n\t<!DOCTYPE html>".utf8)))
        XCTAssertTrue(HuggingFaceModelDownloader.looksLikeHTML(Data("\r\n  <html>".utf8)))

        // UTF-8 BOM, then markup.
        XCTAssertTrue(HuggingFaceModelDownloader.looksLikeHTML(Data(bom + Array("<html>".utf8))))

        // BOM, then whitespace, then an XML declaration.
        XCTAssertTrue(
            HuggingFaceModelDownloader.looksLikeHTML(Data(bom + Array("  \n<?xml version=\"1.0\"?>".utf8)))
        )
    }

    func testLooksLikeHTML_acceptsModelArtifacts() {
        // JSON object (vocab / metadata / Manifest) — note the embedded `<pad>` must NOT
        // trip the detector; only a LEADING `<` does.
        XCTAssertFalse(HuggingFaceModelDownloader.looksLikeHTML(Data("{\"0\": \"<pad>\", \"1\": \"a\"}".utf8)))
        // JSON array body.
        XCTAssertFalse(HuggingFaceModelDownloader.looksLikeHTML(Data("[1, 2, 3]".utf8)))
        // MIL program text (`model.mil`).
        XCTAssertFalse(HuggingFaceModelDownloader.looksLikeHTML(Data("program(1.0)\n[buildInfo = ...]".utf8)))
        // Binary CoreML / Mach-O magic prefix.
        XCTAssertFalse(HuggingFaceModelDownloader.looksLikeHTML(Data([0xcf, 0xfa, 0xed, 0xfe, 0x07, 0x00])))
        // Leading-NUL binary (e.g. coremldata.bin / weight.bin style payloads).
        XCTAssertFalse(HuggingFaceModelDownloader.looksLikeHTML(Data([0x00, 0x00, 0x01, 0x3c, 0x68])))
        // Empty payload.
        XCTAssertFalse(HuggingFaceModelDownloader.looksLikeHTML(Data()))
        // A stray `<` NOT followed by a markup-ish byte must not be over-rejected.
        XCTAssertFalse(HuggingFaceModelDownloader.looksLikeHTML(Data("< not markup".utf8)))
        XCTAssertFalse(HuggingFaceModelDownloader.looksLikeHTML(Data("<".utf8)))
    }

    func testValidateDownloadedFile_rejectsHTMLBodyAndAcceptsJSON() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FluidVoice-ValidateTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // HTML body written without an HTML Content-Type (response: nil) must still be
        // rejected by the byte-sniff path.
        let htmlURL = dir.appendingPathComponent("coremldata.bin")
        try Data("<!DOCTYPE html><html><body>Blocked</body></html>".utf8).write(to: htmlURL)
        XCTAssertThrowsError(
            try HuggingFaceModelDownloader.validateDownloadedFile(
                at: htmlURL,
                response: nil,
                relativePath: "coremldata.bin"
            )
        )

        // A real JSON vocab payload must pass validation.
        let jsonURL = dir.appendingPathComponent("parakeet_v3_vocab.json")
        try Data("{\"0\": \"<pad>\", \"1\": \"the\"}".utf8).write(to: jsonURL)
        XCTAssertNoThrow(
            try HuggingFaceModelDownloader.validateDownloadedFile(
                at: jsonURL,
                response: nil,
                relativePath: "parakeet_v3_vocab.json"
            )
        )
    }

    func testCachedFileIsMarkup_detectsCachedCorruptHTMLAndAcceptsModelData() throws {
        // Guards the #353 cached-file path: a corrupt HTML payload already on disk (cached
        // before download-time validation existed) must be detected so it is re-downloaded,
        // while a real model artifact must not be flagged, and an unreadable path must be
        // treated as valid (never deleted on uncertainty).
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FluidVoice-CachedMarkupTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // A cached HTML/proxy page persisted as a model file must be detected as markup.
        let htmlURL = dir.appendingPathComponent("coremldata.bin")
        try Data("<!DOCTYPE html><html><body>Blocked by proxy</body></html>".utf8).write(to: htmlURL)
        XCTAssertTrue(HuggingFaceModelDownloader.cachedFileIsMarkup(at: htmlURL))

        // A real JSON vocab payload must not be flagged.
        let jsonURL = dir.appendingPathComponent("parakeet_v3_vocab.json")
        try Data("{\"0\": \"<pad>\", \"1\": \"the\"}".utf8).write(to: jsonURL)
        XCTAssertFalse(HuggingFaceModelDownloader.cachedFileIsMarkup(at: jsonURL))

        // An unreadable / missing path must be treated as valid (conservative on read error).
        let missingURL = dir.appendingPathComponent("does-not-exist.bin")
        XCTAssertFalse(HuggingFaceModelDownloader.cachedFileIsMarkup(at: missingURL))
    }

    func testCachedPayloadContainsMarkup_detectsCorruptFileInPresentArtifactTree() throws {
        // Guards the #353 provider-PREFLIGHT path: a corrupt HTML payload nested inside a
        // present `.mlpackage` bundle (or a loose required file) must be detected so the preflight
        // re-downloads instead of trusting a file-existence/manifest check, while a valid cached
        // tree must not be flagged, and missing/empty required entries stay conservative.
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FluidVoice-CachedPayloadTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // A realistic `.mlpackage` layout: a JSON manifest plus a nested binary weight payload.
        let packageName = "encoder.mlpackage"
        let weightsDir = root.appendingPathComponent(packageName)
            .appendingPathComponent("Data/com.apple.CoreML/weights", isDirectory: true)
        try FileManager.default.createDirectory(at: weightsDir, withIntermediateDirectories: true)
        let manifestURL = root.appendingPathComponent(packageName).appendingPathComponent("Manifest.json")
        try Data("{\"fileFormatVersion\": \"1.0.0\"}".utf8).write(to: manifestURL)
        let weightURL = weightsDir.appendingPathComponent("weight.bin")
        try Data([0x00, 0x01, 0x02, 0x03, 0x04]).write(to: weightURL)

        // A loose required file (e.g. a tokenizer) with real binary content.
        let tokenizerURL = root.appendingPathComponent("tokenizer.model")
        try Data([0x0a, 0x09, 0x05, 0x00]).write(to: tokenizerURL)

        let entries = [packageName, "tokenizer.model"]

        // An all-valid tree must not be flagged.
        XCTAssertFalse(
            HuggingFaceModelDownloader.cachedPayloadContainsMarkup(root: root, relativePaths: entries)
        )

        // A proxy HTML page persisted as a binary INSIDE the package must be detected.
        try Data("<!DOCTYPE html><html><body>Blocked by proxy</body></html>".utf8).write(to: weightURL)
        XCTAssertTrue(
            HuggingFaceModelDownloader.cachedPayloadContainsMarkup(root: root, relativePaths: entries)
        )

        // Restore the binary; corrupt the loose required file instead — must still be detected.
        try Data([0x00, 0x01, 0x02, 0x03, 0x04]).write(to: weightURL)
        try Data("<html><head></head></html>".utf8).write(to: tokenizerURL)
        XCTAssertTrue(
            HuggingFaceModelDownloader.cachedPayloadContainsMarkup(root: root, relativePaths: entries)
        )

        // Missing entries and an empty required directory are conservative: never flagged corrupt
        // on uncertainty (incompleteness is the existence check's concern, not this one's).
        try Data([0x0a, 0x09, 0x05, 0x00]).write(to: tokenizerURL)
        let emptyPackage = root.appendingPathComponent("empty.mlpackage", isDirectory: true)
        try FileManager.default.createDirectory(at: emptyPackage, withIntermediateDirectories: true)
        XCTAssertFalse(
            HuggingFaceModelDownloader.cachedPayloadContainsMarkup(
                root: root,
                relativePaths: ["empty.mlpackage", "does-not-exist.json"]
            )
        )
    }

    private static func modelDirectoryForRun() -> URL {
        // Use a stable path on CI so GitHub Actions cache can speed up runs.
        if ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true" ||
            ProcessInfo.processInfo.environment["CI"] == "true"
        {
            guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
                preconditionFailure("Could not find caches directory")
            }
            return caches.appendingPathComponent("WhisperModels")
        }

        // Local runs: isolate per test execution.
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("FluidVoiceTests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        return base.appendingPathComponent("WhisperModels", isDirectory: true)
    }

    private static func createSparseFile(at url: URL, size: Int64) throws {
        _ = FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: UInt64(size))
        try handle.close()
    }

    private static func normalize(_ text: String) -> String {
        let lowered = text.lowercased()
        let noPunct = lowered.unicodeScalars.map { scalar -> Character in
            if CharacterSet.punctuationCharacters.contains(scalar) { return " " }
            return Character(scalar)
        }
        return String(noPunct)
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private func withRestoredDefaults(keys: [String], run: () -> Void) {
        let defaults = UserDefaults.standard
        var snapshot: [String: Any] = [:]
        for key in keys {
            if let value = defaults.object(forKey: key) {
                snapshot[key] = value
            }
        }

        defer {
            for key in keys {
                if let previous = snapshot[key] {
                    defaults.set(previous, forKey: key)
                } else {
                    defaults.removeObject(forKey: key)
                }
            }
        }

        run()
    }

    private func withPromptSettingsRestored(run: () -> Void) {
        self.withRestoredDefaults(
            keys: [
                self.dictationPromptProfilesKey,
                self.appPromptBindingsKey,
                self.selectedDictationPromptIDKey,
                self.selectedEditPromptIDKey,
                self.dictationPromptOffKey,
                self.editPromptOffKey,
                self.defaultDictationPromptOverrideKey,
                self.defaultEditPromptOverrideKey,
            ],
            run: run
        )
    }

    private func withProviderSettingsRestoredAsync(run: () async -> Void) async {
        let keys = [self.savedProvidersKey, self.selectedProviderIDKey,
                    self.availableModelsByProviderKey, self.selectedModelByProviderKey]
        let defaults = UserDefaults.standard
        let snapshot = Dictionary(uniqueKeysWithValues: keys.compactMap { key in
            defaults.object(forKey: key).map { (key, $0) }
        })
        defer {
            for key in keys {
                if let value = snapshot[key] { defaults.set(value, forKey: key) }
                else { defaults.removeObject(forKey: key) }
            }
        }
        await run()
    }

    private func withProviderSettingsRestored(run: () -> Void) {
        self.withRestoredDefaults(
            keys: [
                self.savedProvidersKey,
                self.selectedProviderIDKey,
                self.availableModelsByProviderKey,
                self.selectedModelByProviderKey,
            ],
            run: run
        )
    }

    private func withPromptAndProviderSettingsRestored(run: () -> Void) {
        self.withRestoredDefaults(
            keys: [
                self.dictationPromptProfilesKey,
                self.appPromptBindingsKey,
                self.selectedDictationPromptIDKey,
                self.selectedEditPromptIDKey,
                self.dictationPromptOffKey,
                self.editPromptOffKey,
                self.defaultDictationPromptOverrideKey,
                self.defaultEditPromptOverrideKey,
                self.savedProvidersKey,
                self.selectedProviderIDKey,
                self.availableModelsByProviderKey,
                self.selectedModelByProviderKey,
                self.verifiedProviderFingerprintsKey,
                self.verifiedPrivateAIModelFingerprintsKey,
                self.privateAISelectedModelIDKey,
            ],
            run: run
        )
    }
}

extension DictationE2ETests {
    func testSpokenFormattingActionsUseSharedPrefix() {
        self.withRestoredDefaults(keys: self.punctuationFormattingDefaultsKeys) {
            let settings = SettingsStore.shared
            UserDefaults.standard.set(true, forKey: self.autoConvertPunctuationEnabledKey)
            settings.punctuationDictionaryPrefix = "literal"
            settings.spokenFormattingActionRules = SettingsStore.defaultSpokenFormattingActionRules

            XCTAssertEqual(
                ASRService.applySpokenPunctuationFormatting("First literal next line second"),
                "First\nsecond"
            )
            XCTAssertEqual(
                ASRService.applySpokenPunctuationFormatting("First literal next paragraph second"),
                "First\n\nsecond"
            )
            XCTAssertEqual(
                ASRService.applySpokenPunctuationFormatting("one literal tab two"),
                "one\ttwo"
            )
            XCTAssertEqual(
                ASRService.applySpokenPunctuationFormatting("one   literal space   two"),
                "one two"
            )
            XCTAssertEqual(
                ASRService.applySpokenPunctuationFormatting("First next line second"),
                "First next line second"
            )
        }
    }

    func testSpokenFormattingActionsRemoveAdjacentGeneratedPeriodsOnly() {
        self.withRestoredDefaults(keys: self.punctuationFormattingDefaultsKeys) {
            let settings = SettingsStore.shared
            UserDefaults.standard.set(true, forKey: self.autoConvertPunctuationEnabledKey)
            settings.punctuationDictionaryPrefix = "literal"
            settings.spokenFormattingActionRules = SettingsStore.defaultSpokenFormattingActionRules

            XCTAssertEqual(
                ASRService.applySpokenPunctuationFormatting("First. literal new line. Second"),
                "First\nSecond"
            )
            XCTAssertEqual(
                ASRService.applySpokenPunctuationFormatting("First. literal new paragraph. Second"),
                "First\n\nSecond"
            )
            XCTAssertEqual(
                ASRService.applySpokenPunctuationFormatting("one. literal tab. two"),
                "one\ttwo"
            )
            XCTAssertEqual(
                ASRService.applySpokenPunctuationFormatting("one. literal space. two"),
                "one two"
            )
            XCTAssertEqual(
                ASRService.applySpokenPunctuationFormatting("First literal period literal new line Second"),
                "First.\nSecond"
            )
            XCTAssertEqual(
                ASRService.applySpokenPunctuationFormatting("First literal new line, Second"),
                "First\nSecond"
            )
            XCTAssertEqual(
                ASRService.applySpokenPunctuationFormatting("First literal new paragraph, Second"),
                "First\n\nSecond"
            )
            XCTAssertEqual(
                ASRService.applySpokenPunctuationFormatting("First literal new line literal comma Second"),
                "First\n, Second"
            )
            XCTAssertEqual(
                ASRService.applySpokenPunctuationFormatting("one literal tab, two"),
                "one\t, two"
            )
        }
    }

    func testSpokenFormattingActionsCanBeCustomizedAndUnset() {
        self.withRestoredDefaults(keys: self.punctuationFormattingDefaultsKeys) {
            let settings = SettingsStore.shared
            UserDefaults.standard.set(true, forKey: self.autoConvertPunctuationEnabledKey)
            settings.spokenFormattingActionRules = [
                SettingsStore.SpokenFormattingActionRule(
                    action: .newLine,
                    aliases: ["drop down"]
                ),
                SettingsStore.SpokenFormattingActionRule(
                    action: .tab,
                    aliases: [],
                    isEnabled: true
                ),
                SettingsStore.SpokenFormattingActionRule(
                    action: .space,
                    aliases: ["little gap"],
                    isEnabled: false
                ),
            ]

            XCTAssertEqual(
                ASRService.applySpokenPunctuationFormatting("First literal drop down second"),
                "First\nsecond"
            )
            XCTAssertEqual(
                ASRService.applySpokenPunctuationFormatting("literal tab"),
                "literal tab"
            )
            XCTAssertEqual(
                ASRService.applySpokenPunctuationFormatting("literal little gap"),
                "literal little gap"
            )
        }
    }

    func testSpokenFormattingActionAliasesRejectPunctuationAndActionConflicts() {
        self.withRestoredDefaults(keys: self.punctuationFormattingDefaultsKeys) {
            let settings = SettingsStore.shared
            settings.spokenFormattingActionRules = [
                SettingsStore.SpokenFormattingActionRule(
                    action: .newLine,
                    aliases: ["comma", "shared action", "drop down"]
                ),
                SettingsStore.SpokenFormattingActionRule(
                    action: .newParagraph,
                    aliases: ["shared action", "paragraph break"]
                ),
            ]

            let rules = settings.spokenFormattingActionRules
            XCTAssertEqual(rules.first { $0.action == .newLine }?.aliases, ["shared action", "drop down"])
            XCTAssertEqual(rules.first { $0.action == .newParagraph }?.aliases, ["paragraph break"])

            UserDefaults.standard.set(true, forKey: self.autoConvertPunctuationEnabledKey)
            XCTAssertEqual(ASRService.applySpokenPunctuationFormatting("literal comma"), ",")
            XCTAssertEqual(ASRService.applySpokenPunctuationFormatting("literal shared action"), "\n")
        }
    }

    func testSpokenFormattingActionRulesRoundTripAndLegacyBackupsPreserveCurrentRules() async throws {
        let defaults = UserDefaults.standard
        let originalValue = defaults.object(forKey: self.spokenFormattingActionRulesKey)
        defer {
            if let originalValue {
                defaults.set(originalValue, forKey: self.spokenFormattingActionRulesKey)
            } else {
                defaults.removeObject(forKey: self.spokenFormattingActionRulesKey)
            }
        }

        let settings = SettingsStore.shared
        let backedUpRules = [
            SettingsStore.SpokenFormattingActionRule(
                action: .newLine,
                aliases: ["line break"]
            ),
            SettingsStore.SpokenFormattingActionRule(
                action: .tab,
                aliases: ["indent"],
                isEnabled: false
            ),
        ]
        settings.spokenFormattingActionRules = backedUpRules

        let document = try await BackupService.shared.makeBackupDocument()
        let encoded = try BackupService.shared.encode(document)
        let decoded = try BackupService.shared.decode(encoded)
        XCTAssertEqual(decoded.settings.spokenFormattingActionRules, settings.spokenFormattingActionRules)

        settings.spokenFormattingActionRules = SettingsStore.defaultSpokenFormattingActionRules
        settings.restore(from: decoded.settings)
        XCTAssertEqual(settings.spokenFormattingActionRules, decoded.settings.spokenFormattingActionRules)

        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        var encodedSettings = try XCTUnwrap(root["settings"] as? [String: Any])
        encodedSettings.removeValue(forKey: "spokenFormattingActionRules")
        root["settings"] = encodedSettings
        let legacyBackup = try BackupService.shared.decode(JSONSerialization.data(withJSONObject: root))
        XCTAssertNil(legacyBackup.settings.spokenFormattingActionRules)

        let rulesBeforeLegacyRestore = [
            SettingsStore.SpokenFormattingActionRule(
                action: .newParagraph,
                aliases: ["keep this paragraph"]
            ),
        ]
        settings.spokenFormattingActionRules = rulesBeforeLegacyRestore
        let normalizedRulesBeforeLegacyRestore = settings.spokenFormattingActionRules
        settings.restore(from: legacyBackup.settings)
        XCTAssertEqual(settings.spokenFormattingActionRules, normalizedRulesBeforeLegacyRestore)
    }

    func testBackupKeepsDeprecatedIndependentVolumeKeyAndDecodesWithoutIt() async throws {
        let document = try await BackupService.shared.makeBackupDocument()
        let encoded = try BackupService.shared.encode(document)
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        var encodedSettings = try XCTUnwrap(root["settings"] as? [String: Any])
        XCTAssertEqual(encodedSettings["transcriptionSoundIndependentVolume"] as? Bool, false)

        encodedSettings.removeValue(forKey: "transcriptionSoundIndependentVolume")
        root["settings"] = encodedSettings
        let strippedBackup = try BackupService.shared.decode(JSONSerialization.data(withJSONObject: root))
        XCTAssertNil(strippedBackup.settings.transcriptionSoundIndependentVolume)
    }
}

@MainActor
final class OverlayFailureStateTests: XCTestCase {
    func testAIFailurePresentationOnlyRunsForPersistedFallbackOutput() {
        XCTAssertTrue(
            DictationAIFailurePresentationPolicy.shouldPresent(
                shouldPersistOutputs: true,
                fallbackReason: "offline"
            )
        )
        XCTAssertFalse(
            DictationAIFailurePresentationPolicy.shouldPresent(
                shouldPersistOutputs: false,
                fallbackReason: "offline"
            ),
            "Onboarding sandbox failures must not create retry UI or system notifications"
        )
        XCTAssertFalse(
            DictationAIFailurePresentationPolicy.shouldPresent(
                shouldPersistOutputs: true,
                fallbackReason: nil
            )
        )
    }

    func testConfigurationFailureNotificationPointsToProviderSetup() {
        let message = DictationAIFailurePresentationPolicy.notificationMessage(
            for: AIProcessingError.missingAPIKey(provider: "OpenAI")
        )

        XCTAssertEqual(message, "API key not set for OpenAI. Open Cloud AI Providers in Speech & AI.")
    }

    func testCustomNonRetryableMessage() {
        let state = NotchContentState.shared
        defer {
            state.showAIProcessingFailure()
            state.clearAIProcessingFailure()
        }

        state.showAIProcessingFailure(
            message: "Edit Mode cannot be used with Fluid-1",
            canRetry: false
        )

        XCTAssertTrue(state.isAIProcessingFailureVisible)
        XCTAssertEqual(state.aiProcessingFailureMessage, "Edit Mode cannot be used with Fluid-1")
        XCTAssertFalse(state.canRetryAIProcessingFailure)

        state.showAIProcessingFailure()

        XCTAssertEqual(state.aiProcessingFailureMessage, "AI Enhancement failed")
        XCTAssertTrue(state.canRetryAIProcessingFailure)
    }
}

final class AudioBudgetMeasurementGateTests: XCTestCase {
    func testMeasurementRequiresMatchingRevisionAndBudget() {
        let gate = AudioBudgetMeasurementGate(revision: 7, budgetBytes: 1000)

        XCTAssertTrue(gate.accepts(currentRevision: 7, currentBudgetBytes: 1000))
        XCTAssertFalse(gate.accepts(currentRevision: 8, currentBudgetBytes: 1000))
        XCTAssertFalse(gate.accepts(currentRevision: 7, currentBudgetBytes: 2000))
    }

    func testPendingOrReferencedAudioIsNeverDeletedAsOrphan() {
        XCTAssertFalse(
            DictationAudioHistoryStore.shouldDeleteUnreferencedAudioFile(
                fileName: "pending.wav",
                referencedFileNames: [],
                pendingFileNames: ["pending.wav"]
            )
        )
        XCTAssertFalse(
            DictationAudioHistoryStore.shouldDeleteUnreferencedAudioFile(
                fileName: "saved.wav",
                referencedFileNames: ["saved.wav"],
                pendingFileNames: []
            )
        )
        XCTAssertTrue(
            DictationAudioHistoryStore.shouldDeleteUnreferencedAudioFile(
                fileName: "orphan.wav",
                referencedFileNames: [],
                pendingFileNames: []
            )
        )
    }
}

@MainActor
final class SimpleUpdaterTests: XCTestCase {
    func testInstallStatusClosesWithoutTerminatingTheOldApp() throws {
        let updater = SimpleUpdater()
        updater.updatesEnabledForTesting = true
        let version = "status-test-\(UUID().uuidString)"
        updater.showUpdateInstallStatus(version: version)
        defer { updater.dismissUpdateInstallStatus() }
        let window = try XCTUnwrap(NSApplication.shared.windows.first {
            $0.title == "Installing \(AppBrand.appName) \(version)"
        })
        XCTAssertTrue(window.isVisible)

        // The updater closes its window after the file swap, before asking AppKit to
        // relaunch/quit. The old process intentionally stays alive throughout this test.
        updater.dismissUpdateInstallStatus()
        XCTAssertFalse(window.isVisible)
        updater.dismissUpdateInstallStatus()
        XCTAssertFalse(window.isVisible)

        updater.showUpdateInstallStatus(version: version)
        let replacement = try XCTUnwrap(NSApplication.shared.windows.first {
            $0.title == "Installing \(AppBrand.appName) \(version)" && $0.isVisible
        })
        XCTAssertFalse(replacement === window)
        updater.dismissUpdateInstallStatus()
        XCTAssertFalse(replacement.isVisible)
    }

    func testUpdateOperationGateAllowsOnlyOneActiveInstall() {
        var gate = UpdateOperationGate()

        XCTAssertTrue(gate.begin())
        XCTAssertTrue(gate.isActive)
        XCTAssertFalse(gate.begin())

        gate.finish()

        XCTAssertFalse(gate.isActive)
        XCTAssertTrue(gate.begin())
    }
}

extension DictationE2ETests {
    func testDictionaryLearningSelectsCorrectRepeatedOccurrence() throws {
        let text = "open flued voice now then open flued voice now"
        let words = text.split(separator: " ").enumerated().map { index, token in
            let start = Double(index < 5 ? index : index + 100)
            return ASRWordTiming(text: String(token), start: start, end: start + 0.4)
        }
        // Sample IDs verify copying/offsets only; this is not a speech recognition fixture.
        let samples = (0..<(120 * 16_000)).map { Float($0) }
        let now = Date(timeIntervalSince1970: 1000)
        let recording = try XCTUnwrap(DictionaryLearningRecording(
            alignment: DictionaryLearningAlignment(modelKey: "parakeet-v3", words: words), samples: samples, now: now
        ))
        let selection = (text as NSString).range(of: "flued voice", options: .backwards)
        let evidence = try DictionaryLearningAlignmentResolver.resolve(
            recording: recording,
            deliveredTextBeforeEdit: text,
            selectedUTF16Range: selection,
            observedText: "flued voice",
            now: now
        )
        XCTAssertEqual(evidence.recordingID, recording.id)
        XCTAssertEqual(evidence.sourceWordRange, 6..<8)
        XCTAssertGreaterThan(evidence.sourceSampleRange.lowerBound, 100 * 16_000)
        XCTAssertLessThanOrEqual(evidence.samples.count, 238_080)
        XCTAssertEqual(evidence.samples.first, samples[evidence.sourceSampleRange.lowerBound])
        XCTAssertEqual(evidence.sourceSampleRange.lowerBound + evidence.focalSampleRange.lowerBound, 106 * 16_000)
        XCTAssertEqual(evidence.sourceSampleRange.lowerBound + evidence.focalSampleRange.upperBound, Int(107.4 * 16_000))
    }

    func testDictionaryLearningPreservesFormattingAndRejectsAmbiguousRewrite() throws {
        let now = Date(timeIntervalSince1970: 1000)
        func receipt(_ text: String) throws -> DictionaryLearningRecording {
            let words = text.split(separator: " ").enumerated().map { index, token in
                ASRWordTiming(text: String(token), start: Double(index), end: Double(index) + 0.5)
            }
            return try XCTUnwrap(DictionaryLearningRecording(
                alignment: DictionaryLearningAlignment(modelKey: "parakeet-v3", words: words),
                samples: [Float](repeating: 0, count: 16_000 * 15),
                now: now
            ))
        }
        let formatted = "Open, FLUED VOICE now."
        let evidence = try DictionaryLearningAlignmentResolver.resolve(
            recording: receipt("open flued voice now"),
            deliveredTextBeforeEdit: formatted,
            selectedUTF16Range: (formatted as NSString).range(of: "FLUED VOICE"),
            observedText: "FLUED VOICE",
            now: now
        )
        XCTAssertEqual(evidence.sourceWordRange, 1..<3)

        let withoutFiller = "please open flued voice now thanks"
        let anchored = try DictionaryLearningAlignmentResolver.resolve(
            recording: receipt("um please open flued voice now thanks"),
            deliveredTextBeforeEdit: withoutFiller,
            selectedUTF16Range: (withoutFiller as NSString).range(of: "flued voice"),
            observedText: "flued voice",
            now: now
        )
        XCTAssertEqual(anchored.sourceWordRange, 3..<5)

        let ambiguous = "please open flued voice now"
        XCTAssertThrowsError(try DictionaryLearningAlignmentResolver.resolve(
            recording: receipt("well open flued voice now and open flued voice now"),
            deliveredTextBeforeEdit: ambiguous,
            selectedUTF16Range: (ambiguous as NSString).range(of: "flued voice"),
            observedText: "flued voice",
            now: now
        )) { XCTAssertEqual($0 as? DictionaryLearningAlignmentError, .ambiguousSource) }
        let rewritten = "please launch flued voice today"
        XCTAssertThrowsError(try DictionaryLearningAlignmentResolver.resolve(
            recording: receipt("open flued voice now"),
            deliveredTextBeforeEdit: rewritten,
            selectedUTF16Range: (rewritten as NSString).range(of: "flued voice"),
            observedText: "flued voice",
            now: now
        )) { XCTAssertEqual($0 as? DictionaryLearningAlignmentError, .ambiguousSource) }
    }

    func testHistoryLearningAlignsChangedDecodeOnlyBetweenUniqueAnchors() throws {
        let now = Date(timeIntervalSince1970: 1000)
        func resolve(_ original: String, _ decoded: String, _ selected: String) throws -> Range<Int> {
            let words = decoded.split(separator: " ").enumerated().map { index, text in
                ASRWordTiming(text: String(text), start: Double(index), end: Double(index) + 0.5)
            }
            let recording = try XCTUnwrap(DictionaryLearningRecording(
                alignment: .init(modelKey: "parakeet-v3", words: words),
                samples: [Float](repeating: 0, count: 16_000 * 20), now: now
            ))
            return try DictionaryLearningAlignmentResolver.resolve(
                recording: recording, deliveredTextBeforeEdit: original,
                selectedUTF16Range: (original as NSString).range(of: selected), observedText: selected, now: now
            ).sourceWordRange
        }
        XCTAssertEqual(try resolve("flued voice opens now", "fluid voice opens now", "flued voice"), 0..<2)
        XCTAssertEqual(try resolve("please open flued voice now thanks", "please open fluid voice now thanks", "flued voice"), 2..<4)
        XCTAssertEqual(try resolve("please open flued voice", "please open fluid voice", "flued voice"), 2..<4)
        XCTAssertThrowsError(try resolve("open flued voice now thanks", "open fluid voice now thanks open fluid voice now thanks", "flued voice"))
        XCTAssertThrowsError(try resolve("flued voice", "fluid voice", "flued voice"))
        XCTAssertThrowsError(try resolve(
            "please open flued voice now thanks and open flued voice now",
            "please open fluid voice now thanks and open flued voice now thanks", "flued voice"
        ), "An exact match at another occurrence must not override the changed selected occurrence")
    }

    func testDictionaryLearningRejectsExpiredAndInvalidEvidence() throws {
        let now = Date(timeIntervalSince1970: 1000)
        let words = [ASRWordTiming(text: "hello", start: 0.1, end: 0.5)]
        let recording = try XCTUnwrap(DictionaryLearningRecording(
            alignment: DictionaryLearningAlignment(modelKey: "parakeet-v3", words: words),
            samples: [Float](repeating: 0, count: 16_000),
            now: now
        ))
        XCTAssertThrowsError(try DictionaryLearningAlignmentResolver.resolve(
            recording: recording,
            deliveredTextBeforeEdit: "hello",
            selectedUTF16Range: NSRange(location: 0, length: 5),
            observedText: "hello",
            now: recording.expiresAt
        )) { XCTAssertEqual($0 as? DictionaryLearningAlignmentError, .expired) }
        XCTAssertThrowsError(try DictionaryLearningAlignmentResolver.resolve(
            recording: recording,
            deliveredTextBeforeEdit: "hello",
            selectedUTF16Range: NSRange(location: Int.max, length: 5),
            observedText: "hello",
            now: now
        )) { XCTAssertEqual($0 as? DictionaryLearningAlignmentError, .invalidSelection) }
        let invalid = try XCTUnwrap(DictionaryLearningRecording(
            alignment: DictionaryLearningAlignment(modelKey: "parakeet-v3", words: [ASRWordTiming(text: "hello", start: .nan, end: 0.5)]),
            samples: [Float](repeating: 0, count: 16_000),
            now: now
        ))
        XCTAssertThrowsError(try DictionaryLearningAlignmentResolver.resolve(
            recording: invalid,
            deliveredTextBeforeEdit: "hello",
            selectedUTF16Range: NSRange(location: 0, length: 5),
            observedText: "hello",
            now: now
        )) { XCTAssertEqual($0 as? DictionaryLearningAlignmentError, .invalidTiming) }
    }

    func testDictionaryLearningRequiresWholeTimedCompound() throws {
        let now = Date(timeIntervalSince1970: 1000)
        let text = "use white label today"
        let recording = try XCTUnwrap(DictionaryLearningRecording(
            alignment: .init(modelKey: "synthetic", words: [
                .init(text: "use", start: 0, end: 0.4),
                .init(text: "white label", start: 0.5, end: 1.5),
                .init(text: "today", start: 1.6, end: 2)
            ]), samples: [Float](repeating: 0, count: 48_000), now: now
        ))
        for partial in ["white", "label", "use white", "label today"] {
            XCTAssertThrowsError(try DictionaryLearningAlignmentResolver.resolve(
                recording: recording, deliveredTextBeforeEdit: text,
                selectedUTF16Range: (text as NSString).range(of: partial), observedText: partial, now: now
            ), "A partial lexical selection cannot borrow the whole compound's audio") {
                XCTAssertEqual($0 as? DictionaryLearningAlignmentError, .invalidTiming)
            }
        }
        let complete = try DictionaryLearningAlignmentResolver.resolve(
            recording: recording, deliveredTextBeforeEdit: text,
            selectedUTF16Range: (text as NSString).range(of: "white label"), observedText: "white label", now: now
        )
        XCTAssertEqual(complete.sourceWordRange, 1..<2)
        XCTAssertEqual(complete.focalSampleRange, 8_000..<24_000)
    }

    func testDictionaryLearningRejectsOverlappingOrInvalidNeighbourTimings() throws {
        let now = Date(timeIntervalSince1970: 1000)
        let text = "before target after"
        let validBefore = ASRWordTiming(text: "before", start: 0.1, end: 0.8)
        let validAfter = ASRWordTiming(text: "after", start: 1.6, end: 2)
        let invalidNeighbours: [(ASRWordTiming, ASRWordTiming)] = [
            (.init(text: "before", start: 0.1, end: 1.01), validAfter),
            (validBefore, .init(text: "after", start: 1.49, end: 2)),
            (.init(text: "before", start: .nan, end: 0.8), validAfter),
            (validBefore, .init(text: "after", start: 1.6, end: .infinity)),
            (.init(text: "before", start: 0.8, end: 0.1), validAfter),
            (validBefore, .init(text: "after", start: 1.6, end: 4))
        ]
        for (before, after) in invalidNeighbours {
            let recording = try XCTUnwrap(DictionaryLearningRecording(
                alignment: .init(modelKey: "synthetic", words: [
                    before, .init(text: "target", start: 1, end: 1.5), after
                ]), samples: [Float](repeating: 0, count: 48_000), now: now
            ))
            XCTAssertThrowsError(try DictionaryLearningAlignmentResolver.resolve(
                recording: recording, deliveredTextBeforeEdit: text,
                selectedUTF16Range: (text as NSString).range(of: "target"), observedText: "target", now: now
            )) { XCTAssertEqual($0 as? DictionaryLearningAlignmentError, .invalidTiming) }
        }
    }

    func testDictionaryLearningKeepsExactFocalAudioWithTouchingOrSeparatedNeighbours() throws {
        let now = Date(timeIntervalSince1970: 1000)
        let text = "before target after"
        // These IDs prove only which samples are selected, not speech quality.
        let samples = (0..<48_000).map { Float($0) }
        for (previousEnd, nextStart) in [(1.0, 1.5), (0.8, 1.8)] {
            let recording = try XCTUnwrap(DictionaryLearningRecording(
                alignment: .init(modelKey: "synthetic", words: [
                    .init(text: "before", start: 0, end: previousEnd),
                    .init(text: "target", start: 1, end: 1.5),
                    .init(text: "after", start: nextStart, end: 2)
                ]), samples: samples, now: now
            ))
            let evidence = try DictionaryLearningAlignmentResolver.resolve(
                recording: recording, deliveredTextBeforeEdit: text,
                selectedUTF16Range: (text as NSString).range(of: "target"), observedText: "target", now: now
            )
            XCTAssertEqual(evidence.sourceWordRange, 1..<2)
            let sourceStart = evidence.sourceSampleRange.lowerBound
            XCTAssertEqual(sourceStart + evidence.focalSampleRange.lowerBound, 16_000)
            XCTAssertEqual(sourceStart + evidence.focalSampleRange.upperBound, 24_000)
            XCTAssertEqual(Array(evidence.samples[evidence.focalSampleRange]), Array(samples[16_000..<24_000]))
        }
    }
}

extension DictationE2ETests {
    func testDictionaryLearningDurabilityIdempotencyAndDeletion() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("profiles.json")
        let store = PronunciationDictionaryStore(fileURL: url)
        let entryID = UUID()
        let evidenceID = UUID()
        let evidence = DictionaryLearningAudioEvidence(
            recordingID: UUID(),
            modelKey: "parakeet-v3",
            observedText: "flued voice",
            sourceWordRange: 1..<3,
            sourceSampleRange: 0..<3200,
            focalSampleRange: 1280..<2560,
            samples: Array(repeating: 0, count: 3200)
        )
        let capture = PronunciationEnrollmentCapture(values: [1, 0], sourceFrameCount: 1, modelKey: "parakeet-v3")
        let revision = await store.revision(for: entryID)
        var inserted: [Bool] = []
        for id in [evidenceID, evidenceID, UUID()] {
            try inserted.append(await store.learnOriginalAudio(
                entryID: entryID,
                label: "FluidVoice",
                evidenceID: id,
                evidence: evidence,
                capture: capture,
                expectedRevision: revision
            ))
        }
        XCTAssertEqual(inserted, [true, false, false], "Rollback must know whether this call actually inserted evidence")
        do {
            try await store.learnOriginalAudio(entryID: entryID, label: "ChangedMeaning", evidenceID: UUID(), evidence: evidence, capture: capture, expectedRevision: revision)
            XCTFail("A reused dictionary UUID must not relabel old pronunciation evidence")
        } catch { XCTAssertEqual(error as? PronunciationDictionaryStoreError, .staleEvidence) }
        let conflictingEntry = UUID()
        let conflictingRevision = await store.revision(for: conflictingEntry)
        do {
            try await store.learnOriginalAudio(
                entryID: conflictingEntry,
                label: "AnotherWord",
                evidenceID: evidenceID,
                evidence: evidence,
                capture: capture,
                expectedRevision: conflictingRevision
            )
            XCTFail("An event UUID cannot overwrite another word's audio")
        } catch { XCTAssertEqual(error as? PronunciationDictionaryStoreError, .inconsistentEnrollment) }
        let loaded = await PronunciationDictionaryStore(fileURL: url).allProfiles()
        XCTAssertEqual(loaded.count, 1)
        XCTAssertEqual(loaded.first?.enrollments.count, 1, "Retrying one recording occurrence must not create multiple examples")
        XCTAssertEqual(loaded.first?.enrollments.first?.observedText, "flued voice")
        XCTAssertEqual(loaded.first?.isEligibleForMatching, true)
        XCTAssertEqual(loaded.first?.enrollments.first?.values, capture.values)
        let audioDirectory = directory.appendingPathComponent("pronunciation-audio")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: audioDirectory.path).count, 1)
        try await store.delete(dictionaryEntryID: entryID)
        let deleted = await store.allProfiles()
        XCTAssertTrue(deleted.isEmpty)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: audioDirectory.path).isEmpty)
        do {
            try await store.learnOriginalAudio(entryID: entryID, label: "FluidVoice", evidenceID: UUID(), evidence: evidence, capture: capture, expectedRevision: revision)
            XCTFail("Late extraction must not resurrect a deleted entry")
        } catch {
            XCTAssertEqual(error as? PronunciationDictionaryStoreError, .staleEvidence)
        }
    }

    func testDictionaryLearningRejectsInvalidCaptureWithoutPartialProfile() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PronunciationDictionaryStore(fileURL: directory.appendingPathComponent("profiles.json"))
        let id = UUID()
        let revision = await store.revision(for: id)
        let evidence = DictionaryLearningAudioEvidence(
            recordingID: UUID(),
            modelKey: "parakeet-v3",
            observedText: "test",
            sourceWordRange: 0..<1,
            sourceSampleRange: 0..<1,
            focalSampleRange: 0..<1,
            samples: [0]
        )
        do {
            try await store.learnOriginalAudio(
                entryID: id,
                label: "Test",
                evidenceID: UUID(),
                evidence: evidence,
                capture: PronunciationEnrollmentCapture(values: [.nan], sourceFrameCount: 1, modelKey: "parakeet-v3"),
                expectedRevision: revision
            )
            XCTFail("Non-finite embeddings must never be activated")
        } catch {
            XCTAssertEqual(error as? PronunciationDictionaryStoreError, .inconsistentEnrollment)
        }
        let profiles = await store.allProfiles()
        XCTAssertTrue(profiles.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        try await store.replaceAllProfiles([])
        do {
            try await store.learnOriginalAudio(
                entryID: id,
                label: "Test",
                evidenceID: UUID(),
                evidence: evidence,
                capture: PronunciationEnrollmentCapture(values: [1], sourceFrameCount: 1, modelKey: "parakeet-v3"),
                expectedRevision: revision
            )
            XCTFail("Import must invalidate pending original-audio learning")
        } catch { XCTAssertEqual(error as? PronunciationDictionaryStoreError, .staleEvidence) }
    }

    #if arch(arm64)
    func testRejectedSpeechCannotUseUpTheCorrectionMatchLimit() throws {
        let sample = PronunciationEnrollmentCapture(values: [1, 0], sourceFrameCount: 5, modelKey: "parakeet-v3", originalAudioID: UUID(), observedText: "synthetik")
        var profile = PronunciationDictionaryProfile(dictionaryEntryID: UUID(), label: "Synthetic", modelKey: "parakeet-v3", hiddenSize: 2, enrollments: [sample])
        let words = ["one", "two", "three", "synthetik"].enumerated().map { index, text in
            let start = Double(index) * 0.48
            return TimedTranscriptWord(text: text, startTime: start, endTime: start + 0.4, confidence: 1)
        }
        let matches = [Float(0.84), 0.83, 0.82, 0.75].enumerated().map { index, score in
            PronunciationWindowMatch(prototypeIndex: 0, score: score, frameRange: (6 * index)..<(6 * index + 5))
        }
        let provider = FluidAudioProvider(configureWordBoosting: false)
        let index = WordAudioOverlapIndex(words: words)
        let accepted = try provider.correctionMatches(matches, profiles: [profile], words: words, wordIndex: index, entries: [])
        XCTAssertEqual(accepted.map(\.frameRange), [18..<23])
        profile.matchThreshold = 0.65
        let capped = try provider.correctionMatches(matches, profiles: [profile], words: words, wordIndex: index, entries: [])
        XCTAssertEqual(capped.map(\.frameRange), [0..<5, 6..<11, 12..<17])
        let free = try provider.correctionMatches(matches, profiles: [profile], words: words, wordIndex: index,
            entries: [.init(triggers: ["one two", "three"], replacement: "Number")])
        XCTAssertEqual(free.map(\.frameRange), [18..<23])
    }

    func testDictionaryLearningCombinedDecisionAndConflictingLabels() {
        let id = UUID()
        let otherID = UUID()
        let sample = PronunciationEnrollmentCapture(values: [1, 0], sourceFrameCount: 5, modelKey: "parakeet-v3", originalAudioID: UUID(), observedText: "fluid boys")
        let profile = PronunciationDictionaryProfile(dictionaryEntryID: id, label: "FluidVoice", modelKey: "parakeet-v3", hiddenSize: 2, enrollments: [sample])
        XCTAssertTrue(DictionaryPronunciationDecision.accepts(score: 0.75, heardText: "Fluid boys!", profile: profile))
        XCTAssertFalse(DictionaryPronunciationDecision.accepts(score: 0.69, heardText: "fluid boys", profile: profile))
        XCTAssertFalse(DictionaryPronunciationDecision.accepts(score: 0.75, heardText: "other speech", profile: profile))
        XCTAssertTrue(DictionaryPronunciationDecision.accepts(score: 0.9, heardText: "fluid voice", profile: profile))
        XCTAssertFalse(DictionaryPronunciationDecision.accepts(score: .nan, heardText: "fluid boys", profile: profile))
        let result = ASRResult(text: "fluid voice", confidence: 1, duration: 1, processingTime: 0, tokenTimings: [
            TokenTiming(token: "▁fluid", tokenId: 1, startTime: 0, endTime: 0.24, confidence: 1),
            TokenTiming(token: "▁voice", tokenId: 2, startTime: 0.24, endTime: 0.48, confidence: 1),
        ])
        let match = PronunciationWindowMatch(prototypeIndex: 0, score: 0.9, frameRange: 0..<6)
        XCTAssertEqual(FluidAudioProvider.applyPronunciationMatches(result: result, matches: [match], profiles: [profile], labels: [id: "FluidVoice"]), "FluidVoice")
        XCTAssertEqual(FluidAudioProvider.applyPronunciationMatches(result: result, matches: [match], profiles: [profile], labels: [id: "ChangedMeaning"]), result.text)
        var incompatible = profile
        incompatible.enrollments[0].extractorVersion = "another-vector-space"
        XCTAssertTrue(incompatible.isEligibleForMatching, "Storage validates shape; the provider validates its feature recipe")
        let matchingEntry = SettingsStore.CustomDictionaryEntry(id: id, triggers: ["FluidVoice"], replacement: "FluidVoice")
        XCTAssertTrue(FluidAudioProvider.matchingProfiles([incompatible], entries: [matchingEntry], includeManual: true).isEmpty)
        let other = PronunciationDictionaryProfile(dictionaryEntryID: otherID, label: "Other", modelKey: "parakeet-v3", hiddenSize: 2, enrollments: [sample])
        let competitor = PronunciationWindowMatch(prototypeIndex: 1, score: 0.88, frameRange: 0..<6)
        XCTAssertEqual(
            FluidAudioProvider.applyPronunciationMatches(result: result, matches: [match, competitor], profiles: [profile, other], labels: [id: "FluidVoice", otherID: "Other"]),
            result.text
        )
    }
    #endif
}

private actor DictionaryLearningTestExtractor {
    var calls = 0
    let started: XCTestExpectation
    let cancelled: XCTestExpectation
    init(started: XCTestExpectation, cancelled: XCTestExpectation) {
        self.started = started
        self.cancelled = cancelled
    }

    func extract(_ evidence: DictionaryLearningAudioEvidence) async throws -> PronunciationEnrollmentCapture {
        self.calls += 1
        if self.calls == 1 {
            self.started.fulfill()
            do { try await Task.sleep(for: .seconds(30)) } catch { self.cancelled.fulfill(); throw error }
        }
        return PronunciationEnrollmentCapture(values: [1, 0], sourceFrameCount: 1, modelKey: evidence.modelKey)
    }
}

extension DictationE2ETests {
    func testCompletedCorrectionsPublishAudioBeforeEntriesAndSurviveNextCorrection() async throws {
        let settings = SettingsStore.shared
        let previousEntries = settings.customDictionaryEntries
        let previousEnabled = settings.automaticDictionaryLearningEnabled
        defer {
            settings.customDictionaryEntries = previousEntries
            settings.automaticDictionaryLearningEnabled = previousEnabled
        }
        settings.automaticDictionaryLearningEnabled = true
        for revokeFirst in [false, true] {
            settings.customDictionaryEntries = []
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            let store = PronunciationDictionaryStore(fileURL: directory.appendingPathComponent("profiles.json"))
            var idle = false
            var firstValid = true
            let worker = DictionaryAudioLearningService(store: store,
                extract: { evidence in PronunciationEnrollmentCapture(values: [1, 0], sourceFrameCount: 1, modelKey: evidence.modelKey) },
                canProcess: { idle })
            let published = expectation(description: "Every accepted correction published after audio persistence")
            published.expectedFulfillmentCount = revokeFirst ? 4 : 5
            let observer = NotificationCenter.default.addObserver(forName: .dictionaryReplacementsDidChange, object: nil, queue: .main) { _ in
                published.fulfill()
            }
            defer { NotificationCenter.default.removeObserver(observer) }
            func evidence(_ heard: String) -> DictionaryLearningAudioEvidence {
                DictionaryLearningAudioEvidence(recordingID: UUID(), modelKey: "parakeet-v3", observedText: heard,
                    sourceWordRange: 0..<1, sourceSampleRange: 0..<1, focalSampleRange: 0..<1, samples: [0])
            }
            let first = evidence("fooo"), second = evidence("baad")
            XCTAssertTrue(worker.learnCorrection(candidate: .init(heardText: "fooo", correctedText: "Foo"),
                evidence: first, isValid: { firstValid }))
            XCTAssertTrue(worker.learnCorrection(candidate: .init(heardText: "baad", correctedText: "Bad"),
                evidence: second, isValid: { true }))
            for label in ["Third", "Fourth", "Fifth"] {
                XCTAssertTrue(worker.learnCorrection(candidate: .init(heardText: "mistyped", correctedText: label),
                    evidence: evidence("mistyped"), isValid: { true }))
            }
            XCTAssertTrue(settings.customDictionaryEntries.isEmpty, "No empty entry may precede persisted original audio")
            firstValid = !revokeFirst
            idle = true
            worker.activityDidEnd()
            // The settings notification precedes the final commitOriginalAudio await.
            // Wait for the queue to release that request within the same five-second budget.
            let deadline = ContinuousClock.now + .seconds(5)
            await fulfillment(of: [published], timeout: 5)
            while worker.pendingCount > 0, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(worker.pendingCount, 0)
            let profiles = await store.allProfiles()
            XCTAssertEqual(profiles.count, revokeFirst ? 4 : 5)
            let expected = Set(["Bad", "Third", "Fourth", "Fifth"] + (revokeFirst ? [] : ["Foo"]))
            XCTAssertEqual(Set(settings.customDictionaryEntries.map(\.replacement)), expected)
            XCTAssertTrue(settings.customDictionaryEntries.allSatisfy { $0.triggers.isEmpty })
            XCTAssertTrue(profiles.allSatisfy { $0.enrollments.count == 1 })
            await worker.prepareForPrivateProfileTransition()
        }
    }

    func testSequentialCorrectionsKeepOriginalRepeatedAudioOccurrence() throws {
        let original = "fooo then baad and fooo"
        let words = original.split(separator: " ").enumerated().map {
            ASRWordTiming(text: String($0.element), start: Double($0.offset) * 0.2, end: Double($0.offset + 1) * 0.2)
        }
        let recording = try XCTUnwrap(DictionaryLearningRecording(alignment: .init(modelKey: "parakeet-v3", words: words), samples: Array(repeating: 0, count: 16_000)))
        var map = DictionaryCorrectionTextMap(originalText: original)
        let plan = try XCTUnwrap(DictionaryCorrectionReplacementPlan(sourceText: original, range: (original as NSString).range(of: "fooo"), replacement: "Foo"))
        for range in plan.ranges.reversed() { XCTAssertTrue(map.replace(range: range, replacement: "Foo")) }
        let next = try XCTUnwrap(map.originalRange(for: (map.text as NSString).range(of: "baad")))
        let evidence = try DictionaryLearningAlignmentResolver.resolve(recording: recording, deliveredTextBeforeEdit: original,
            selectedUTF16Range: next, observedText: "baad")
        XCTAssertEqual(evidence.sourceWordRange, 2..<3)
        let repeated = try XCTUnwrap(map.originalRange(for: (map.text as NSString).range(of: "Foo", options: .backwards)))
        let last = try DictionaryLearningAlignmentResolver.resolve(recording: recording, deliveredTextBeforeEdit: original,
            selectedUTF16Range: repeated, observedText: "fooo")
        XCTAssertEqual(last.sourceWordRange, 4..<5)
        XCTAssertEqual(last.focalSampleRange.lowerBound + last.sourceSampleRange.lowerBound, 12_800)
    }

    func testDictionaryLearningDefersToDictationAndRetriesOnce() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PronunciationDictionaryStore(fileURL: directory.appendingPathComponent("profiles.json"))
        let entry = SettingsStore.CustomDictionaryEntry(triggers: ["flued"], replacement: "Fluid")
        let evidence = DictionaryLearningAudioEvidence(
            recordingID: UUID(),
            modelKey: "parakeet-v3",
            observedText: "flued",
            sourceWordRange: 0..<1,
            sourceSampleRange: 0..<1280,
            focalSampleRange: 0..<1280,
            samples: Array(repeating: 0, count: 1280)
        )
        let started = self.expectation(description: "Background extraction started")
        let cancelled = self.expectation(description: "Dictation cancelled background work")
        let extractor = DictionaryLearningTestExtractor(started: started, cancelled: cancelled)
        var idle = true
        let service = DictionaryAudioLearningService(store: store, extract: { try await extractor.extract($0) }, canProcess: { idle }, isCurrent: { $0 == entry })
        let eventID = UUID()
        service.learn(entry: entry, evidenceID: eventID, evidence: evidence)
        service.learn(entry: entry, evidenceID: eventID, evidence: evidence)
        await self.fulfillment(of: [started], timeout: 2)
        XCTAssertEqual(service.pendingCount, 1)
        idle = false
        service.cancelForRecording()
        await self.fulfillment(of: [cancelled], timeout: 2)
        let duringDictation = await store.allProfiles()
        XCTAssertTrue(duringDictation.isEmpty)
        idle = true
        service.activityDidEnd()
        for _ in 0..<200 where service.pendingCount > 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(service.pendingCount, 0)
        let profiles = await store.allProfiles()
        XCTAssertEqual(profiles.first?.enrollments.count, 1)
        let calls = await extractor.calls
        XCTAssertEqual(calls, 2)
    }

    func testHistoryLearningTargetCreatesAcousticOnlyEntryAndReusesExisting() throws {
        let source = "please open flued voice now"
        let range = (source as NSString).range(of: "flued voice")
        let corrected = "please open Fluid Voice now"
        let history = TranscriptionHistoryEntry(rawText: source, processedText: source, appName: "", windowTitle: "",
            wasAIProcessed: false, correctedRawText: corrected)
        let selection = try XCTUnwrap(DictionaryHistoryWordSelection(entryID: history.id, sourceText: source, range: range, isOriginal: true))
        let candidate = AutomaticDictionaryCorrectionCandidate(heardText: "flued voice", correctedText: "Fluid Voice", sourceUTF16Range: range)
        let created = try XCTUnwrap(HistoryDictionaryAudioLearningService.targetEntry(candidate: candidate, selection: selection, history: history, entries: []))
        XCTAssertEqual(created.replacement, "Fluid Voice")
        XCTAssertTrue(created.triggers.isEmpty)
        XCTAssertEqual(created, HistoryDictionaryAudioLearningService.targetEntry(candidate: candidate, selection: selection, history: history, entries: []))
        let existing = SettingsStore.CustomDictionaryEntry(triggers: ["another"], replacement: "Fluid Voice")
        XCTAssertEqual(HistoryDictionaryAudioLearningService.targetEntry(candidate: candidate, selection: selection, history: history, entries: [existing]), existing)
        XCTAssertTrue(DictionaryAudioLearningService.entryStillEligible(created, entries: [], allowMissing: true))
        XCTAssertTrue(DictionaryAudioLearningService.entryStillEligible(created, entries: [created], allowMissing: true))
        XCTAssertFalse(DictionaryAudioLearningService.entryStillEligible(created, entries: [existing], allowMissing: true))
        XCTAssertNil(HistoryDictionaryAudioLearningService.targetEntry(candidate: candidate, selection: selection, history: history, entries: [existing, created]))
    }

    func testHistoryLearningTargetAcceptsExplicitCrossScriptNames() throws {
        for (heard, intended) in [("PGI", "Pichi AI"), ("Пичи ай", "Pichi AI"), ("INblement", "AIEnablement")] {
            let range = NSRange(location: 0, length: heard.utf16.count)
            let history = TranscriptionHistoryEntry(rawText: heard, processedText: heard, appName: "", windowTitle: "",
                wasAIProcessed: false, correctedRawText: intended)
            let selection = try XCTUnwrap(DictionaryHistoryWordSelection(entryID: history.id, sourceText: heard, range: range, isOriginal: true))
            let candidate = AutomaticDictionaryCorrectionCandidate(heardText: heard, correctedText: intended, sourceUTF16Range: range)
            let entry = try XCTUnwrap(HistoryDictionaryAudioLearningService.targetEntry(candidate: candidate, selection: selection, history: history, entries: []))
            XCTAssertEqual(entry.replacement, intended)
            XCTAssertTrue(entry.triggers.isEmpty)
        }
    }

    func testHistoryLearningTargetRequiresConfirmedReplay() throws {
        let source = "doctor"
        let history = TranscriptionHistoryEntry(rawText: source, processedText: source, appName: "", windowTitle: "", wasAIProcessed: false)
        let range = NSRange(location: 0, length: source.utf16.count)
        let selection = try XCTUnwrap(DictionaryHistoryWordSelection(entryID: history.id, sourceText: source, range: range, isOriginal: true))
        let unchanged = AutomaticDictionaryCorrectionCandidate(heardText: source, correctedText: source, sourceUTF16Range: range)
        XCTAssertNil(HistoryDictionaryAudioLearningService.targetEntry(candidate: unchanged, selection: selection, history: history, entries: []))
        let confirmed = TranscriptionHistoryEntry(id: history.id, rawText: source, processedText: source, appName: "", windowTitle: "",
            wasAIProcessed: false, correctedRawText: source,
            sourceFragments: [.init(location: 0, length: source.utf16.count, text: source)])
        let result = try XCTUnwrap(HistoryDictionaryAudioLearningService.targetEntry(candidate: unchanged, selection: selection, history: confirmed, entries: []))
        XCTAssertTrue(result.triggers.isEmpty)
    }

    func testHistoryNewEntryIsActivatedAfterEvidenceAndDuplicateIsSavedOnce() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PronunciationDictionaryStore(fileURL: directory.appendingPathComponent("profiles.json"))
        let entry = SettingsStore.CustomDictionaryEntry(triggers: [], replacement: "Fluid")
        let evidence = DictionaryLearningAudioEvidence(recordingID: UUID(), modelKey: "parakeet-v3", observedText: "flued",
            sourceWordRange: 0..<1, sourceSampleRange: 0..<1, focalSampleRange: 0..<1, samples: [0])
        var active = false
        var valid = true
        var idle = false
        var worker: DictionaryAudioLearningService!
        var notifications = 0
        worker = DictionaryAudioLearningService(store: store,
            extract: { _ in PronunciationEnrollmentCapture(values: [1, 0], sourceFrameCount: 1, modelKey: "parakeet-v3") },
            canProcess: { idle }, canProcessHistory: { idle }, isCurrent: { $0 == entry && active })
        let id = UUID()
        let prepare: @MainActor () async throws -> DictionaryLearningAudioEvidence? = { evidence }
        let publish: @MainActor () -> DictionaryAudioLearningService.TargetPublication = { active = true; return .created }
        XCTAssertTrue(worker.enqueue(entry: entry, evidenceID: id, isValid: { valid }, isCurrentBeforePreparation: { valid },
            publishTarget: publish, didPublishTarget: { notifications += 1; worker.cancelForRecording() }, prepare: prepare))
        XCTAssertFalse(worker.enqueue(entry: entry, evidenceID: id, isValid: { valid }, isCurrentBeforePreparation: { valid },
            publishTarget: publish, prepare: prepare))
        XCTAssertFalse(active)
        idle = true
        worker.activityDidEnd()
        for _ in 0..<200 where worker.pendingCount > 0 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(worker.pendingCount, 0)
        XCTAssertTrue(active)
        XCTAssertEqual(notifications, 1)
        let profiles = await store.allProfiles()
        XCTAssertEqual(profiles.first?.enrollments.count, 1)
        valid = false
        XCTAssertFalse(worker.enqueue(entry: entry, evidenceID: UUID(), isValid: { valid }, isCurrentBeforePreparation: { valid }, prepare: prepare))
        await worker.prepareForPrivateProfileTransition()
    }

    func testDictionaryEntriesNoticeDoesNotResetOrCancelNextQueuedLearning() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PronunciationDictionaryStore(fileURL: directory.appendingPathComponent("profiles.json"))
        let entry = SettingsStore.CustomDictionaryEntry(triggers: [], replacement: "Fluid")
        let secondRecording = UUID()
        func evidence(_ recording: UUID) -> DictionaryLearningAudioEvidence {
            DictionaryLearningAudioEvidence(recordingID: recording, modelKey: "parakeet-v3", observedText: "flued",
                sourceWordRange: 0..<1, sourceSampleRange: 0..<1, focalSampleRange: 0..<1, samples: [0])
        }
        let first = evidence(UUID()), second = evidence(secondRecording)
        let observed = expectation(description: "deferred vocabulary observer ran")
        let secondStarted = expectation(description: "second learning job started")
        var idle = false
        var active = false
        let worker = DictionaryAudioLearningService(store: store, extract: { item in
            if item.recordingID == secondRecording {
                secondStarted.fulfill()
                try await Task.sleep(for: .milliseconds(150))
            }
            return PronunciationEnrollmentCapture(values: [1, 0], sourceFrameCount: 1, modelKey: "parakeet-v3")
        }, canProcess: { idle }, canProcessHistory: { idle }, isCurrent: { _ in active })
        let settings = SettingsStore.shared
        let original = settings.customDictionaryEntries
        defer { settings.customDictionaryEntries = original }
        let center = NotificationCenter.default
        let observer = center.publisher(for: .dictionaryReplacementsDidChange)
            .merge(with: center.publisher(for: .parakeetVocabularyDidChange))
            .sink { notice in
                let reload = notice.name == .parakeetVocabularyDidChange
                Task { @MainActor in
                    if reload { worker.cancelForRecording() }
                    XCTAssertFalse(reload)
                    observed.fulfill()
                }
            }
        defer { observer.cancel() }
        XCTAssertTrue(worker.enqueue(entry: entry, evidenceID: UUID(), isValid: { true }, isCurrentBeforePreparation: { true },
            publishTarget: { active = true; settings.customDictionaryEntries = [entry]; return .created }, prepare: { first }))
        XCTAssertTrue(worker.enqueue(entry: entry, evidenceID: UUID(), isValid: { true }, isCurrentBeforePreparation: { true },
            publishTarget: { .unchanged }, prepare: { second }))
        idle = true
        worker.activityDidEnd()
        await fulfillment(of: [observed, secondStarted], timeout: 2)
        for _ in 0..<200 where worker.pendingCount > 0 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(worker.pendingCount, 0)
        let profiles = await store.allProfiles()
        XCTAssertEqual(profiles.first?.enrollments.count, 2)
        await worker.prepareForPrivateProfileTransition()
    }

    func testHistoryNewTargetFailuresDoNotPublishOrLeaveAudio() async throws {
        for failure in ["extract", "save", "publication"] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            let store = PronunciationDictionaryStore(fileURL: directory.appendingPathComponent("profiles.json"))
            let entry = SettingsStore.CustomDictionaryEntry(triggers: [], replacement: "Fluid")
            let evidence = DictionaryLearningAudioEvidence(recordingID: UUID(), modelKey: "parakeet-v3", observedText: "flued",
                sourceWordRange: 0..<1, sourceSampleRange: 0..<1, focalSampleRange: 0..<1, samples: [0])
            var published = false
            let worker = DictionaryAudioLearningService(store: store, extract: { _ in
                if failure == "extract" { throw PronunciationDictionaryStoreError.inconsistentEnrollment }
                return PronunciationEnrollmentCapture(values: failure == "save" ? [.nan] : [1], sourceFrameCount: 1, modelKey: "parakeet-v3")
            }, canProcess: { true }, canProcessHistory: { true }, isCurrent: { _ in published })
            XCTAssertTrue(worker.enqueue(entry: entry, evidenceID: UUID(), isValid: { true }, isCurrentBeforePreparation: { true },
                publishTarget: { if failure == "publication" { return .rejected }; published = true; return .created },
                prepare: { evidence }))
            for _ in 0..<200 where worker.pendingCount > 0 { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(worker.pendingCount, 0, failure)
            XCTAssertFalse(published, failure)
            let profiles = await store.allProfiles()
            XCTAssertTrue(profiles.allSatisfy { $0.enrollments.isEmpty }, failure)
            await worker.prepareForPrivateProfileTransition()
        }
    }

    func testHistoryNewTargetProfileInvalidationDuringExtractionDiscardsEvidence() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PronunciationDictionaryStore(fileURL: directory.appendingPathComponent("profiles.json"))
        let entry = SettingsStore.CustomDictionaryEntry(triggers: [], replacement: "Fluid")
        let evidence = DictionaryLearningAudioEvidence(recordingID: UUID(), modelKey: "parakeet-v3", observedText: "flued",
            sourceWordRange: 0..<1, sourceSampleRange: 0..<1, focalSampleRange: 0..<1, samples: [0])
        let started = expectation(description: "new target extraction started")
        let cancelled = expectation(description: "new target extraction cancelled")
        let extractor = DictionaryLearningTestExtractor(started: started, cancelled: cancelled)
        var valid = true
        var published = false
        let worker = DictionaryAudioLearningService(store: store, extract: { try await extractor.extract($0) },
            canProcess: { true }, canProcessHistory: { true }, isCurrent: { _ in published })
        XCTAssertTrue(worker.enqueue(entry: entry, evidenceID: UUID(), isValid: { valid }, isCurrentBeforePreparation: { valid },
            publishTarget: { published = true; return .created }, prepare: { evidence }))
        await fulfillment(of: [started], timeout: 2)
        valid = false
        await worker.prepareForPrivateProfileTransition()
        await fulfillment(of: [cancelled], timeout: 2)
        XCTAssertFalse(published)
        let profiles = await store.allProfiles()
        XCTAssertTrue(profiles.isEmpty)
    }

    func testHistoryNewTargetForegroundPreemptionKeepsEntryUnpublished() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PronunciationDictionaryStore(fileURL: directory.appendingPathComponent("profiles.json"))
        let entry = SettingsStore.CustomDictionaryEntry(triggers: [], replacement: "Fluid")
        let evidence = DictionaryLearningAudioEvidence(recordingID: UUID(), modelKey: "parakeet-v3", observedText: "flued",
            sourceWordRange: 0..<1, sourceSampleRange: 0..<1, focalSampleRange: 0..<1, samples: [0])
        let started = expectation(description: "new target extraction started before foreground")
        let cancelled = expectation(description: "foreground cancelled new target")
        let extractor = DictionaryLearningTestExtractor(started: started, cancelled: cancelled)
        var valid = true
        var published = false
        let worker = DictionaryAudioLearningService(store: store, extract: { try await extractor.extract($0) },
            canProcess: { true }, canProcessHistory: { true }, isCurrent: { _ in published })
        XCTAssertTrue(worker.enqueue(entry: entry, evidenceID: UUID(), isValid: { valid }, isCurrentBeforePreparation: { valid },
            publishTarget: { published = true; return .created }, prepare: { evidence }))
        await fulfillment(of: [started], timeout: 2)
        await worker.pauseForForegroundAdmission()
        await fulfillment(of: [cancelled], timeout: 2)
        XCTAssertFalse(published)
        let before = await store.allProfiles()
        XCTAssertTrue(before.isEmpty)
        valid = false
        worker.resumeAfterForegroundAdmission()
        for _ in 0..<200 where worker.pendingCount > 0 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(worker.pendingCount, 0)
        XCTAssertFalse(published)
        let after = await store.allProfiles()
        XCTAssertTrue(after.isEmpty)
        await worker.prepareForPrivateProfileTransition()
    }

    func testHistoryLearningPreparationRetiresWithProfileAndDeduplicates() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PronunciationDictionaryStore(fileURL: directory.appendingPathComponent("profiles.json"))
        let entry = SettingsStore.CustomDictionaryEntry(triggers: ["flued"], replacement: "Fluid")
        let evidence = DictionaryLearningAudioEvidence(recordingID: UUID(), modelKey: "parakeet-v3",
            observedText: "flued", sourceWordRange: 0..<1, sourceSampleRange: 0..<1,
            focalSampleRange: 0..<1, samples: [0])
        let started = self.expectation(description: "History preparation started")
        let cancelled = self.expectation(description: "History preparation cancelled")
        let extractor = DictionaryLearningTestExtractor(started: started, cancelled: cancelled)
        let service = DictionaryAudioLearningService(store: store, extract: { try await extractor.extract($0) },
            canProcess: { true }, canProcessHistory: { true }, isCurrent: { $0 == entry })
        let eventID = UUID()
        service.enqueue(entry: entry, evidenceID: eventID, isValid: { true }, prepare: { evidence })
        service.enqueue(entry: entry, evidenceID: eventID, isValid: { true }, prepare: { evidence })
        await self.fulfillment(of: [started], timeout: 2)
        XCTAssertEqual(service.pendingCount, 1)
        await service.prepareForPrivateProfileTransition()
        await self.fulfillment(of: [cancelled], timeout: 2)
        XCTAssertEqual(service.pendingCount, 0)
        let profiles = await store.allProfiles()
        XCTAssertTrue(profiles.isEmpty)
        service.enqueue(entry: entry, evidenceID: UUID(), isValid: { true }, prepare: { evidence })
        XCTAssertEqual(service.pendingCount, 0)
    }

    func testForegroundAdmissionJoinsHistoryRetirementBeforeGrantAndRetriesAfterRelease() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PronunciationDictionaryStore(fileURL: directory.appendingPathComponent("profiles.json"))
        let entry = SettingsStore.CustomDictionaryEntry(triggers: ["flued"], replacement: "Fluid")
        let started = expectation(description: "history decode holds lease")
        let retiring = expectation(description: "cancelled decode is retiring")
        var unblock: CheckedContinuation<Void, Never>?
        var leaseHeld = false
        var foregroundHeld = false
        var calls = 0
        let service = DictionaryAudioLearningService(store: store, canProcess: { !foregroundHeld },
            canProcessHistory: { !foregroundHeld }, isCurrent: { $0 == entry })
        service.enqueue(entry: entry, evidenceID: UUID(), isValid: { true }) {
            calls += 1
            XCTAssertFalse(foregroundHeld)
            XCTAssertFalse(leaseHeld)
            leaseHeld = true
            if calls == 1 {
                started.fulfill()
                do { try await Task.sleep(for: .seconds(30)) } catch {
                    retiring.fulfill()
                    await withCheckedContinuation { unblock = $0 }
                    leaseHeld = false
                    throw error
                }
            }
            leaseHeld = false
            return nil
        }
        await fulfillment(of: [started], timeout: 2)
        let admission = Task { @MainActor in
            await service.pauseForForegroundAdmission()
            XCTAssertFalse(leaseHeld, "foreground must wait for provider retirement")
            foregroundHeld = true
            service.resumeAfterForegroundAdmission()
        }
        await fulfillment(of: [retiring], timeout: 2)
        XCTAssertFalse(foregroundHeld)
        XCTAssertTrue(leaseHeld)
        unblock?.resume()
        await admission.value
        XCTAssertTrue(foregroundHeld)
        XCTAssertEqual(calls, 1)
        foregroundHeld = false
        service.activityDidEnd()
        for _ in 0..<200 where service.pendingCount > 0 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(service.pendingCount, 0)
        await service.prepareForPrivateProfileTransition()
    }

    #if DEBUG
    func testStopDuringHistoryRetirementCancelsActualASRStart() async throws {
        try await self.checkStartCancelledDuringHistoryRetirement(terminate: false)
    }

    func testTerminationDuringHistoryRetirementCancelsActualASRStart() async throws {
        try await self.checkStartCancelledDuringHistoryRetirement(terminate: true)
    }

    private func checkStartCancelledDuringHistoryRetirement(terminate: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PronunciationDictionaryStore(fileURL: directory.appendingPathComponent("profiles.json"))
        let entry = SettingsStore.CustomDictionaryEntry(triggers: ["flued"], replacement: "Fluid")
        let asr = ASRService(meetingModelResidency: MeetingModelResidencyCoordinator())
        asr.useMediaPlaybackForTesting(MediaPlaybackService(transport: MediaPlaybackProcessTransport()))
        asr.micStatus = .authorized
        let started = expectation(description: "history owns actual ASR lease")
        let retiring = expectation(description: "history retirement is suspended")
        var unblock: CheckedContinuation<Void, Never>?
        var historyLease: ASRActivityLease?
        let learning = DictionaryAudioLearningService(store: store,
            canProcess: { asr.activeExclusiveActivity == nil },
            canProcessHistory: { asr.activeExclusiveActivity == nil }, isCurrent: { $0 == entry })
        asr.foregroundLearningForTesting = learning
        learning.enqueue(entry: entry, evidenceID: UUID(), isValid: { true }) {
            let lease = try asr.acquireExclusiveActivity(.fileTranscription)
            historyLease = lease
            started.fulfill()
            do { try await Task.sleep(for: .seconds(30)) } catch {
                retiring.fulfill()
                await withCheckedContinuation { unblock = $0 }
                asr.releaseExclusiveActivity(lease)
                historyLease = nil
                throw error
            }
            asr.releaseExclusiveActivity(lease)
            historyLease = nil
            return nil
        }
        await fulfillment(of: [started], timeout: 2)
        var microphoneStarted = false
        let start = Task { @MainActor in await asr.start(onCaptureStarted: { microphoneStarted = true }) }
        await fulfillment(of: [retiring], timeout: 2)
        XCTAssertTrue(asr.isStarting)
        XCTAssertEqual(asr.activeExclusiveActivity, .fileTranscription)
        XCTAssertNotNil(historyLease)
        let generation = asr.startGenerationForTesting
        let stop = Task { @MainActor in
            if terminate { await asr.shutdownForTermination() }
            else { _ = await asr.stop() }
        }
        // Observe the actual lifecycle invalidation before letting the provider drain.
        for _ in 0..<200 where terminate ? !asr.isTerminatingForTesting : asr.startGenerationForTesting == generation {
            await Task.yield()
        }
        XCTAssertTrue(terminate ? asr.isTerminatingForTesting : asr.startGenerationForTesting != generation)
        XCTAssertFalse(microphoneStarted)
        XCTAssertEqual(asr.activeExclusiveActivity, .fileTranscription)
        unblock?.resume()
        let result = await start.value
        await stop.value
        XCTAssertEqual(result, .failed)
        XCTAssertFalse(asr.isStarting)
        XCTAssertFalse(asr.isRunning)
        XCTAssertFalse(microphoneStarted)
        XCTAssertNil(asr.activeExclusiveActivity)
        await learning.prepareForPrivateProfileTransition()
    }
    #endif

    func testExplicitHistoryPassesIneligibleAutomaticQueueHead() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PronunciationDictionaryStore(fileURL: directory.appendingPathComponent("profiles.json"))
        let entry = SettingsStore.CustomDictionaryEntry(triggers: ["flued"], replacement: "Fluid")
        let evidence = DictionaryLearningAudioEvidence(recordingID: UUID(), modelKey: "parakeet-v3",
            observedText: "flued", sourceWordRange: 0..<1, sourceSampleRange: 0..<1,
            focalSampleRange: 0..<1, samples: [0])
        var historyEligible = false
        let processed = expectation(description: "explicit history processed")
        let service = DictionaryAudioLearningService(store: store, canProcess: { false },
            canProcessHistory: { historyEligible }, isCurrent: { $0 == entry })
        service.learn(entry: entry, evidenceID: UUID(), evidence: evidence)
        service.enqueue(entry: entry, evidenceID: UUID(), isValid: { true }) { processed.fulfill(); return nil }
        historyEligible = true
        service.activityDidEnd()
        await fulfillment(of: [processed], timeout: 2)
        for _ in 0..<200 where service.pendingCount > 1 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(service.pendingCount, 1)
        await service.prepareForPrivateProfileTransition()
    }

    func testDictionaryLearningQueueIsBoundedAndExpiresWithoutSaving() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PronunciationDictionaryStore(fileURL: directory.appendingPathComponent("profiles.json"))
        let entry = SettingsStore.CustomDictionaryEntry(triggers: ["flued"], replacement: "Fluid")
        let evidence = DictionaryLearningAudioEvidence(
            recordingID: UUID(),
            modelKey: "parakeet-v3",
            observedText: "flued",
            sourceWordRange: 0..<1,
            sourceSampleRange: 0..<1,
            focalSampleRange: 0..<1,
            samples: [0]
        )
        let service = DictionaryAudioLearningService(
            store: store,
            lifetime: 0.05,
            extract: { _ in
                XCTFail("Busy dictation must not run the background encoder")
                throw CancellationError()
            },
            canProcess: { false },
            isCurrent: { _ in true }
        )
        for _ in 0..<34 {
            service.learn(entry: entry, evidenceID: UUID(), evidence: evidence)
        }
        XCTAssertEqual(service.pendingCount, 32)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(service.pendingCount, 0)
        let profiles = await store.allProfiles()
        XCTAssertTrue(profiles.isEmpty)
    }
}

extension DictationE2ETests {
    #if arch(arm64)
    func testDictionaryLearningRealAudioRoundTrip() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["FLUIDVOICE_PRONUNCIATION_AUDIO"],
              let modelPath = environment["FLUIDAUDIO_PARAKEET_MODEL_DIR"]
        else { throw XCTSkip("Set the public real-speech fixture and local Parakeet model path") }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let samples = try Array(AudioConverter().resampleAudioFile(path: path).prefix(160_000))
        let models = try await AsrModels.load(from: URL(fileURLWithPath: modelPath), version: .v3)
        let manager = AsrManager(config: ASRConfig(tdtConfig: TdtConfig(blankId: AsrModelVersion.v3.blankId), encoderHiddenSize: 1024))
        try await manager.initialize(models: models)
        let result = try await manager.transcribe(samples, source: .microphone)
        let words = WordAudioChunkExtractor.words(from: result.tokenTimings ?? [])
        let selected = try XCTUnwrap(words.first { $0.startTime < 2 && $0.endTime - $0.startTime >= 0.24 && $0.text.count >= 5 })
        let alignment = DictionaryLearningAlignment(modelKey: "parakeet-v3", words: words.map { ASRWordTiming(text: $0.text, start: $0.startTime, end: $0.endTime) })
        let recording = try XCTUnwrap(DictionaryLearningRecording(alignment: alignment, samples: samples))
        let delivered = words.map(\.text).joined(separator: " ")
        let evidence = try DictionaryLearningAlignmentResolver.resolve(
            recording: recording,
            deliveredTextBeforeEdit: delivered,
            selectedUTF16Range: (delivered as NSString).range(of: selected.text),
            observedText: selected.text
        )
        let entry = SettingsStore.CustomDictionaryEntry(triggers: [selected.text], replacement: "LearnedTarget")
        let store = PronunciationDictionaryStore(fileURL: directory.appendingPathComponent("profiles.json"))
        let service = DictionaryAudioLearningService(store: store, canProcess: { true }, isCurrent: { $0 == entry })
        let started = ProcessInfo.processInfo.systemUptime
        service.learn(entry: entry, evidenceID: UUID(), evidence: evidence)
        for _ in 0..<1000 where service.pendingCount > 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(service.pendingCount, 0)
        let backgroundWallMs = (ProcessInfo.processInfo.systemUptime - started) * 1000
        let profiles = await store.allProfiles()
        let profile = try XCTUnwrap(profiles.first)
        let capture = try XCTUnwrap(profile.enrollments.first)
        XCTAssertEqual(capture.observedText, selected.text)
        XCTAssertEqual(capture.sourceRecordingID, recording.id)
        XCTAssertEqual(profile.enrollments.count, 1)
        await manager.setPronunciationCustomizationEnabled(true)
        let replay = try await manager.transcribe(evidence.samples, source: .microphone)
        let captured = await manager.consumePronunciationEncoderFeatures()
        let features = try XCTUnwrap(captured)
        let prototype = PronunciationEmbedding(values: capture.values, sourceFrameCount: capture.sourceFrameCount)
        let matches = PronunciationEmbeddingMatcher.allMatches(prototypes: [prototype], in: features)[0].map {
            PronunciationWindowMatch(prototypeIndex: 0, score: $0.score, frameRange: $0.frameRange)
        }
        let output = FluidAudioProvider.applyPronunciationMatches(result: replay, matches: matches, profiles: profiles, labels: [entry.id: entry.replacement])
        XCTAssertTrue(output.contains("LearnedTarget"), "The saved original example must be usable by the production matcher")
        let provider = FluidAudioProvider(
            modelOverride: .parakeetTDT,
            configureWordBoosting: false,
            enhancementOptions: FluidAudioProviderEnhancementOptions(experimentalUnifiedFinalEnabled: false, pronunciationMatchingEnabled: false, customDictionaryEntries: []),
            pronunciationStore: store
        )
        try await provider.prepare()
        // Both sides of the comparison must use the same provider and audio lead-in.
        let beforeReuse = try await provider.transcribeFinal(evidence.samples)
        provider.resetStreamingPreviewCache()
        let reuseStart = ProcessInfo.processInfo.systemUptime
        let reused = try await provider.originalAudioEnrollment(evidence)
        XCTAssertEqual(reused?.values, capture.values, "Warm encoder reuse must preserve the exact embedding")
        print("ORIGINAL_AUDIO_ENCODER_REUSE ms=\((ProcessInfo.processInfo.systemUptime - reuseStart) * 1000)")
        let afterReuse = try await provider.transcribeFinal(evidence.samples)
        XCTAssertEqual(afterReuse.text, beforeReuse.text, "Background enrollment must not change later transcription")
        await provider.releaseResidency()
        print("ORIGINAL_AUDIO_ROUNDTRIP backgroundWallMs=\(backgroundWallMs) samples=\(evidence.samples.count)")
        await manager.cleanup()
    }
    #endif
}

extension DictationE2ETests {
    #if arch(arm64)
    func testDictionaryLearningComplementaryRecoveryWithControlledASRErrors() {
        let id = UUID()
        let capture = PronunciationEnrollmentCapture(values: [1, 0], sourceFrameCount: 6, modelKey: "parakeet-v3", originalAudioID: UUID(), observedText: "fluid boys")
        let profile = PronunciationDictionaryProfile(dictionaryEntryID: id, label: "FluidVoice", modelKey: "parakeet-v3", hiddenSize: 2, enrollments: [capture])
        defer { ASRService.invalidateDictionaryCache() }
        self.withRestoredDefaults(keys: [self.customDictionaryEntriesKey]) {
            SettingsStore.shared.customDictionaryEntries = [.init(id: id, triggers: ["fluid boys"], replacement: "FluidVoice")]
            ASRService.invalidateDictionaryCache()
            // Explicit fault injection checks fallback wiring, not real-speech accuracy.
            for (text, score, expected) in [("fluid boys", Float(0.2), "FluidVoice"), ("fluent voice", Float(0.95), "FluidVoice"), ("other words", Float(0.3), "other words")] {
                let parts = text.split(separator: " ")
                let result = ASRResult(text: text, confidence: 1, duration: 1, processingTime: 0, tokenTimings: [
                    TokenTiming(token: "▁" + parts[0], tokenId: 1, startTime: 0, endTime: 0.24, confidence: 1),
                    TokenTiming(token: "▁" + parts[1], tokenId: 2, startTime: 0.24, endTime: 0.48, confidence: 1),
                ])
                let acoustic = FluidAudioProvider.applyPronunciationMatches(
                    result: result,
                    matches: [PronunciationWindowMatch(prototypeIndex: 0, score: score, frameRange: 0..<6)],
                    profiles: [profile],
                    labels: [id: "FluidVoice"]
                )
                XCTAssertEqual(ASRService.applyCustomDictionary(acoustic), expected)
                if text == "fluid boys" { XCTAssertEqual(acoustic, text, "Text fallback must recover an acoustic miss") }
                if text == "fluent voice" { XCTAssertEqual(ASRService.applyCustomDictionary(text), text, "Audio must recover a text-rule miss") }
            }
        }
    }

    func testDictionaryLearningReconciliationCostAtScale() {
        let wordCount = 1200
        let result = ASRResult(
            text: Array(repeating: "spoken", count: wordCount).joined(separator: " "),
            confidence: 1,
            duration: 600,
            processingTime: 0,
            tokenTimings: (0..<wordCount).map { index in
                TokenTiming(token: "▁spoken", tokenId: 1, startTime: Double(index) * 0.48, endTime: Double(index + 1) * 0.48, confidence: 1)
            }
        )
        for count in [1, 10, 1000] {
            let profiles = (0..<count).map { index in
                PronunciationDictionaryProfile(
                    dictionaryEntryID: UUID(),
                    label: "Target\(index)",
                    modelKey: "parakeet-v3",
                    hiddenSize: 2,
                    enrollments: [PronunciationEnrollmentCapture(values: [1, 0], sourceFrameCount: 6, modelKey: "parakeet-v3", originalAudioID: UUID(), observedText: "spoken")]
                )
            }
            let labels = Dictionary(uniqueKeysWithValues: profiles.map { ($0.dictionaryEntryID, $0.label) })
            let matches = (0..<count).map { PronunciationWindowMatch(prototypeIndex: $0, score: 0.95, frameRange: ($0 * 6)..<(($0 + 1) * 6)) }
            var durations: [Double] = []
            for run in 0..<6 {
                let start = ProcessInfo.processInfo.systemUptime
                let output = FluidAudioProvider.applyPronunciationMatches(result: result, matches: matches, profiles: profiles, labels: labels)
                let elapsed = (ProcessInfo.processInfo.systemUptime - start) * 1000
                XCTAssertTrue(output.contains("Target0"))
                if run > 0 { durations.append(elapsed) }
            }
            print("LEARNING_RECONCILIATION profiles=\(count) audioSeconds=600 meanMs=\(durations.reduce(0, +) / Double(durations.count)) maxMs=\(durations.max() ?? 0)")
        }
    }
    #endif
}

extension DictationE2ETests {
    func testDictionaryCanonicalReplacementDoesNotExpandAgain() {
        defer { ASRService.invalidateDictionaryCache() }
        self.withRestoredDefaults(keys: [self.customDictionaryEntriesKey]) {
            SettingsStore.shared.customDictionaryEntries = [
                .init(triggers: ["fluid"], replacement: "Fluid Voice"),
                .init(triggers: ["api"], replacement: "API Client"),
            ]
            ASRService.invalidateDictionaryCache()
            XCTAssertEqual(ASRService.applyCustomDictionary("Fluid Voice and fluid"), "Fluid Voice and Fluid Voice")
            XCTAssertEqual(ASRService.applyCustomDictionary("API Client, api!"), "API Client, API Client!")
            XCTAssertEqual(ASRService.applyCustomDictionary("fluid voice"), "fluid voice")
            let once = ASRService.applyCustomDictionary("fluid and api")
            XCTAssertEqual(ASRService.applyCustomDictionary(once), once)
        }
    }
}

extension DictationE2ETests {
    func testDictionaryCanonicalProtectionPreservesOtherRulesAndLiteralText() {
        defer { ASRService.invalidateDictionaryCache() }
        self.withRestoredDefaults(keys: [self.customDictionaryEntriesKey]) {
            SettingsStore.shared.customDictionaryEntries = [
                .init(triggers: ["client"], replacement: "API Client"),
                .init(triggers: ["apí"], replacement: "$apí client"),
                .init(triggers: ["plain"], replacement: "PLAIN"),
            ]
            ASRService.invalidateDictionaryCache()
            XCTAssertEqual(ASRService.applyCustomDictionary("API Client; client"), "API Client; API Client")
            XCTAssertEqual(ASRService.applyCustomDictionary("apí!"), "$apí client!")
            XCTAssertEqual(ASRService.applyCustomDictionary("plain"), "PLAIN", "Whole-trigger capitalization still applies")
            XCTAssertEqual(ASRService.applyCustomDictionary("clientele"), "clientele", "Word boundaries remain intact")
        }
    }

    #if arch(arm64)
    func testDictionaryCombinedRecoveryDoesNotOverwriteAcousticOutput() {
        defer { ASRService.invalidateDictionaryCache() }
        self.withRestoredDefaults(keys: [self.customDictionaryEntriesKey]) {
            let entry = SettingsStore.CustomDictionaryEntry(triggers: ["fluid"], replacement: "Fluid Voice")
            SettingsStore.shared.customDictionaryEntries = [entry]
            ASRService.invalidateDictionaryCache()
            let result = ASRResult(text: "fluent voice plus fluid", confidence: 1, duration: 2, processingTime: 0, tokenTimings: [
                TokenTiming(token: "▁fluent", tokenId: 1, startTime: 0, endTime: 0.24, confidence: 1),
                TokenTiming(token: "▁voice", tokenId: 2, startTime: 0.24, endTime: 0.48, confidence: 1),
                TokenTiming(token: "▁plus", tokenId: 3, startTime: 0.8, endTime: 1.0, confidence: 1),
                TokenTiming(token: "▁fluid", tokenId: 4, startTime: 1.2, endTime: 1.5, confidence: 1),
            ])
            let capture = PronunciationEnrollmentCapture(values: [1, 0], sourceFrameCount: 6, modelKey: "parakeet-v3", originalAudioID: UUID(), observedText: "fluid")
            let profile = PronunciationDictionaryProfile(dictionaryEntryID: entry.id, label: entry.replacement, modelKey: capture.modelKey, hiddenSize: 2, enrollments: [capture])
            let audioOnly = FluidAudioProvider.applyPronunciationMatches(
                result: result,
                matches: [PronunciationWindowMatch(prototypeIndex: 0, score: 0.95, frameRange: 0..<6)],
                profiles: [profile],
                labels: [entry.id: entry.replacement]
            )
            let textOnly = ASRService.applyCustomDictionary(result.text)
            let combined = ASRService.applyCustomDictionary(audioOnly)
            XCTAssertEqual(audioOnly, "Fluid Voice plus fluid")
            XCTAssertEqual(textOnly, "fluent voice plus Fluid Voice")
            XCTAssertEqual(combined, "Fluid Voice plus Fluid Voice")
        }
    }
    #endif
}

extension DictationE2ETests {
    #if arch(arm64)
    func testOriginalPronunciationKeepsNewPossessiveEnding() {
        let id = UUID()
        let sample = PronunciationEnrollmentCapture(values: [1, 0], sourceFrameCount: 6, modelKey: "parakeet-v3", originalAudioID: UUID(), observedText: "jensen")
        var profile = PronunciationDictionaryProfile(dictionaryEntryID: id, label: "Jensen", modelKey: sample.modelKey, hiddenSize: 2, enrollments: [sample])
        for spoken in ["Jensen's", "Jensen’s"] {
            let result = ASRResult(text: spoken + " project", confidence: 1, duration: 1, processingTime: 0, tokenTimings: [
                TokenTiming(token: "▁" + spoken, tokenId: 1, startTime: 0, endTime: 0.48, confidence: 1),
                TokenTiming(token: "▁project", tokenId: 2, startTime: 0.6, endTime: 0.9, confidence: 1),
            ])
            XCTAssertEqual(
                FluidAudioProvider
                    .applyPronunciationMatches(result: result, matches: [.init(prototypeIndex: 0, score: 0.8835, frameRange: 0..<6)], profiles: [profile], labels: [id: "Jensen"]),
                result.text
            )
        }
        XCTAssertEqual(DictionaryPronunciationDecision.labelPreservingPossessive("Jensen's", heardText: "Jensen's", profile: profile), "Jensen's")
        XCTAssertEqual(DictionaryPronunciationDecision.labelPreservingPossessive("Jensen", heardText: "Jensen", profile: profile), "Jensen")
        profile.enrollments[0].observedText = "Jensen's"
        XCTAssertEqual(
            DictionaryPronunciationDecision.labelPreservingPossessive("Jensen", heardText: "Jensen's", profile: profile),
            "Jensen",
            "An explicitly taught removal keeps its intended meaning"
        )
    }

    func testApprovedCorrectionLearnsOriginalRealAudioThroughExistingSession() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["FLUIDVOICE_PRONUNCIATION_AUDIO"], let modelPath = environment["FLUIDAUDIO_PARAKEET_MODEL_DIR"] else {
            throw XCTSkip("Set the public speech fixture and Parakeet model paths")
        }
        let defaults = UserDefaults.standard
        let previousAutomatic = SettingsStore.shared.automaticDictionaryLearningEnabled
        let previousPreview = SettingsStore.shared.pronunciationMatchingEnabled
        SettingsStore.shared.automaticDictionaryLearningEnabled = true
        SettingsStore.shared.pronunciationMatchingEnabled = false
        defer {
            SettingsStore.shared.automaticDictionaryLearningEnabled = previousAutomatic
            SettingsStore.shared.pronunciationMatchingEnabled = previousPreview
        }
        let previousEntries = defaults.object(forKey: self.customDictionaryEntriesKey)
        defer {
            if let previousEntries { defaults.set(previousEntries, forKey: self.customDictionaryEntriesKey) } else { defaults.removeObject(forKey: self.customDictionaryEntriesKey) }
            ASRService.invalidateDictionaryCache()
        }
        let profile = PrivateProfileStorage.current
        let folder = profile.rootDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = PronunciationDictionaryStore(fileURL: folder.appendingPathComponent("profiles.json"), profile: profile)
        let fullSamples = try AudioConverter().resampleAudioFile(path: path)
        let samples = Array(fullSamples.prefix(160_000))
        let models = try await AsrModels.load(from: URL(fileURLWithPath: modelPath), version: .v3)
        let manager = AsrManager(config: ASRConfig(tdtConfig: TdtConfig(blankId: AsrModelVersion.v3.blankId), encoderHiddenSize: 1024))
        try await manager.initialize(models: models)
        let transcription = try await manager.transcribe(samples, source: .microphone)
        await manager.cleanup()
        let words = WordAudioChunkExtractor.words(from: transcription.tokenTimings ?? [])
        let word = try XCTUnwrap(words.first { $0.text.count >= 5 && $0.startTime < 2 && $0.endTime - $0.startTime >= 0.24 })
        let delivered = words.map(\.text).joined(separator: " ")
        let oldRange = (delivered as NSString).range(of: word.text)
        let intended = "PersonalName"
        let edited = (delivered as NSString).replacingCharacters(in: oldRange, with: intended)
        var candidate = try XCTUnwrap(AutomaticDictionaryCorrectionDetector.candidate(
            before: delivered,
            after: edited,
            insertedRange: NSRange(location: 0, length: (delivered as NSString).length),
            allowsInsertionAtEnd: true
        ))
        let recording = try XCTUnwrap(DictionaryLearningRecording(
            alignment: .init(modelKey: "parakeet-v3", words: words.map { .init(text: $0.text, start: $0.startTime, end: $0.endTime) }),
            samples: samples
        ))
        candidate.audioEvidence = try DictionaryLearningAlignmentResolver.resolve(
            recording: recording,
            deliveredTextBeforeEdit: delivered,
            selectedUTF16Range: XCTUnwrap(candidate.sourceUTF16Range),
            observedText: candidate.heardText
        )
        let worker = DictionaryAudioLearningService(store: store, canProcess: { true })
        let session = AutomaticDictionaryTrainingSession(candidate: candidate, asr: AppServices.shared.asr, audioLearning: worker)
        let before = await store.allProfiles()
        XCTAssertTrue(before.isEmpty, "Detection alone cannot activate acoustic learning")
        let provider = FluidAudioProvider(modelOverride: .parakeetTDT, configureWordBoosting: false, pronunciationStore: store)
        try await provider.prepare()
        let beforeApproval = try await provider.transcribeFinal(samples)
        XCTAssertFalse(beforeApproval.text.contains(intended))
        session.addOnlyCorrection()
        XCTAssertEqual(session.screen, .success)
        let entry = try XCTUnwrap(SettingsStore.shared.customDictionaryEntries.first { $0.replacement == intended })
        XCTAssertTrue(entry.triggers.contains(candidate.heardText.lowercased()))
        for _ in 0..<1000 where worker.pendingCount > 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(worker.pendingCount, 0)
        let learned = await store.allProfiles()
        XCTAssertEqual(learned.count, 1)
        XCTAssertEqual(learned.first?.dictionaryEntryID, entry.id)
        XCTAssertEqual(learned.first?.label, intended)
        XCTAssertEqual(learned.first?.enrollments.first?.sourceRecordingID, recording.id)
        XCTAssertEqual(learned.first?.enrollments.first?.observedText, candidate.heardText)
        XCTAssertEqual(learned.first?.enrollments.count, 1)
        // A claimed spelling belongs to the text pass. Check the actual delivered result
        // first, then isolate acoustic transfer by removing the fixture's spelling only.
        provider.resetStreamingPreviewCache()
        let both = try await provider.transcribeFinal(samples)
        XCTAssertTrue(ASRService.applyCustomDictionary(both.text).contains(intended))
        var acousticOnly = entry
        acousticOnly.triggers = []
        SettingsStore.shared.customDictionaryEntries = [acousticOnly]
        XCTAssertFalse(ASRService.applyCustomDictionary(beforeApproval.text).contains(intended))
        provider.resetStreamingPreviewCache()
        let corrected = try await provider.transcribeFinal(samples)
        XCTAssertTrue(corrected.text.contains(intended), "Approved audio must work without the Advanced Preview switch")
        provider.resetStreamingPreviewCache()
        let aligned = try await provider.transcribeWithWordTimings(samples)
        XCTAssertTrue(aligned.result.text.contains(intended))
        provider.resetStreamingPreviewCache()
        _ = try await provider.transcribeStreaming(Array(fullSamples.prefix(320_000)))
        _ = try await provider.transcribeStreaming(fullSamples)
        let longResult = try await provider.transcribeFinal(fullSamples)
        XCTAssertTrue(longResult.text.contains(intended), "Automatic evidence also participates in incremental long dictation")
        if let prefix = environment["PICHI_DICTIONARY_HOLDOUT_PREFIX"] {
            let target = try XCTUnwrap(environment["PICHI_DICTIONARY_HOLDOUT_TARGET"])
            XCTAssertEqual(candidate.heardText.lowercased(), target.lowercased())
            // Measure transfer on new speech only. Never pass these clips to the learner.
            var positives = 0, falseMatches = 0
            for index in 1...6 {
                let probe = try AudioConverter().resampleAudioFile(path: prefix + String(index) + ".wav")
                let lease = UUID()
                try provider.beginAdmittedTranscription(leaseID: lease)
                let output: ASRTranscriptionResult
                do { output = try await provider.transcribeFinal(probe) } catch {
                    await provider.endAdmittedTranscription(leaseID: lease)
                    throw error
                }
                await provider.endAdmittedTranscription(leaseID: lease)
                let applied = output.text.contains(intended)
                if index <= 3 {
                    if applied { positives += 1 }
                } else if applied {
                    falseMatches += 1
                }
                print("DICTIONARY_HOLDOUT case=\(index) expected=\(index <= 3) changed=\(applied)")
            }
            print("DICTIONARY_HOLDOUT positives=\(positives)/3 false=\(falseMatches)/3")
            XCTAssertEqual(positives, 3, "Every held-out target must activate the approved correction")
            XCTAssertEqual(falseMatches, 0, "A similar sentence alone does not justify a substitution")
        }
        SettingsStore.shared.automaticDictionaryLearningEnabled = false
        let previousMatcher = DictionaryMatcherExperiment.sharedFeaturesEnabled
        defer { DictionaryMatcherExperiment.setEnabled(previousMatcher) }
        DictionaryMatcherExperiment.setEnabled(false)
        provider.resetStreamingPreviewCache()
        let disabled = try await provider.transcribeFinal(samples)
        XCTAssertFalse(disabled.text.contains(intended), "Disabling both modes must preserve baseline ASR")
        await provider.releaseResidency()
    }

    func testWizardPronunciationOptInRequiresThreeSamplesAndPreservesLegacyPolicy() throws {
        let entry = SettingsStore.CustomDictionaryEntry(triggers: ["fluid"], replacement: "Fluid Voice")
        let capture = PronunciationEnrollmentCapture(values: [1, 0], sourceFrameCount: 6, modelKey: "parakeet-v3")
        var profile = PronunciationDictionaryProfile(
            dictionaryEntryID: entry.id,
            label: entry.replacement,
            modelKey: capture.modelKey,
            hiddenSize: 2,
            enrollments: [capture, capture]
        )
        profile.automaticMatchingEnabled = true
        XCTAssertTrue(FluidAudioProvider.matchingProfiles([profile], entries: [entry], includeManual: false, includeOriginal: false).isEmpty)
        profile.enrollments.append(capture)
        XCTAssertEqual(FluidAudioProvider.matchingProfiles([profile], entries: [entry], includeManual: false, includeOriginal: false).count, 1)
        let restored = try JSONDecoder().decode(PronunciationDictionaryProfile.self, from: JSONEncoder().encode(profile))
        XCTAssertEqual(restored.automaticMatchingEnabled, true)
        XCTAssertTrue(FluidAudioProvider.matchingProfiles([profile], entries: [], includeManual: false).isEmpty)
        profile.automaticMatchingEnabled = nil
        XCTAssertTrue(FluidAudioProvider.matchingProfiles([profile], entries: [entry], includeManual: false, includeOriginal: false).isEmpty)
    }

    func testDictionaryAutomaticProfileSelectionPreservesMeaningAndManualOptIn() {
        let entry = SettingsStore.CustomDictionaryEntry(triggers: ["fluid"], replacement: "Fluid Voice")
        let capture = PronunciationEnrollmentCapture(values: [1, 0], sourceFrameCount: 6, modelKey: "parakeet-v3")
        let manual = PronunciationDictionaryProfile(
            dictionaryEntryID: entry.id,
            label: entry.replacement,
            modelKey: capture.modelKey,
            hiddenSize: 2,
            enrollments: [capture, capture, capture]
        )
        XCTAssertTrue(FluidAudioProvider.matchingProfiles([manual], entries: [entry], includeManual: false).isEmpty)
        XCTAssertEqual(FluidAudioProvider.matchingProfiles([manual], entries: [entry], includeManual: true).count, 1)
        var original = manual
        original.enrollments[0].originalAudioID = UUID()
        XCTAssertEqual(FluidAudioProvider.matchingProfiles([original], entries: [entry], includeManual: false).count, 1)
        original.label = "Different Meaning"
        XCTAssertTrue(FluidAudioProvider.matchingProfiles([original], entries: [entry], includeManual: false).isEmpty)
        XCTAssertTrue(FluidAudioProvider.matchingProfiles([original], entries: [entry], includeManual: true).isEmpty)
        XCTAssertTrue(FluidAudioProvider.matchingProfiles([manual], entries: [], includeManual: true).isEmpty)
    }
    #endif
}

extension DictationE2ETests {
    func testDictionaryWalkthroughStatesRenderWithoutCaptureOrPersistence() async {
        let entries = SettingsStore.shared.customDictionaryEntries
        var actions = 0
        for (index, state) in [(0, false, false), (1, true, false), (2, false, true), (3, false, false)].enumerated() {
            for width in [520.0, 900.0] {
                let view = DictionaryWordWizard(
                    word: .constant("FluidVoice"),
                    step: state.0 == 3 ? .review : .recording,
                    count: state.0,
                    heard: "",
                    variants: [],
                    busy: state.1 || state.2,
                    recording: state.1,
                    processing: state.2,
                    starting: false,
                    error: index == 0 ? "Couldn’t capture a voice profile. Try again." : nil,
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
                    onRedo: { actions += 1 },
                    attempts: Array(["boot tea", "Booptie", "FluidVoice"].prefix(state.0))
                )
                .padding(24)
                .frame(width: width, height: 950, alignment: .top)
                .appTheme(.adaptive(accent: FluidBrandColors.blue, colorScheme: .light))
                .environmentObject(AppServices.shared)
                let host = NSHostingView(rootView: view)
                let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 950), styleMask: [.borderless], backing: .buffered, defer: false)
                window.contentView = host
                window.appearance = NSAppearance(named: .aqua)
                window.isReleasedWhenClosed = false
                defer { window.close() }
                window.orderFrontRegardless()
                host.layoutSubtreeIfNeeded()
                host.displayIfNeeded()
                await Task.yield()
            }
        }
        XCTAssertEqual(actions, 0)
        XCTAssertEqual(SettingsStore.shared.customDictionaryEntries, entries)
    }
}

#if arch(arm64)
extension DictationE2ETests {
    func testWordMatchLevelChangesReplacementWithoutWeakeningOtherWords() {
        let id = UUID(), otherID = UUID()
        let sample = PronunciationEnrollmentCapture(values: [1, 0], sourceFrameCount: 6, modelKey: "parakeet-v3")
        var profile = PronunciationDictionaryProfile(dictionaryEntryID: id, label: "Target", modelKey: "parakeet-v3", hiddenSize: 2, enrollments: [sample, sample, sample])
        let result = ASRResult(
            text: "misheard",
            confidence: 0.8,
            duration: 0.48,
            processingTime: 0.1,
            tokenTimings: [TokenTiming(token: "misheard", tokenId: 1, startTime: 0, endTime: 0.48, confidence: 0.8)]
        )
        let match = PronunciationWindowMatch(prototypeIndex: 0, score: 0.49, frameRange: 0..<6)
        XCTAssertEqual(FluidAudioProvider.applyPronunciationMatches(result: result, matches: [match], profiles: [profile], labels: [id: "Target"]), "misheard")
        profile.matchThreshold = 0.45
        XCTAssertEqual(FluidAudioProvider.applyPronunciationMatches(result: result, matches: [match], profiles: [profile], labels: [id: "Target"]), "Target")
        profile.matchThreshold = 0.8
        XCTAssertEqual(FluidAudioProvider.applyPronunciationMatches(result: result, matches: [match], profiles: [profile], labels: [id: "Target"]), "misheard")
        let other = PronunciationDictionaryProfile(dictionaryEntryID: otherID, label: "Other", modelKey: "parakeet-v3", hiddenSize: 2, enrollments: [sample, sample, sample])
        profile.matchThreshold = 0.45
        let otherMatch = PronunciationWindowMatch(prototypeIndex: 1, score: 0.65, frameRange: 0..<6)
        XCTAssertEqual(
            FluidAudioProvider.applyPronunciationMatches(result: result, matches: [otherMatch], profiles: [profile, other], labels: [id: "Target", otherID: "Other"]),
            "misheard"
        )
    }
}
#endif

#if arch(arm64)
extension DictationE2ETests {
    func testPronunciationMatchesIndividualRecordingsWithoutAveraging() throws {
        let id = UUID()
        let samples = [[Float(1), 0], [0, 1], [-1, 0]].map {
            PronunciationEnrollmentCapture(values: $0, sourceFrameCount: 6, modelKey: "parakeet-v3")
        }
        let profile = PronunciationDictionaryProfile(dictionaryEntryID: id, label: "Target", modelKey: "parakeet-v3", hiddenSize: 2, enrollments: samples)
        let references = DictionaryPronunciationReferences.make(profiles: [profile], hiddenSize: 2)
        XCTAssertEqual(references.count, 3)
        XCTAssertEqual(references.map(\.sampleNumber), [1, 2, 3])
        XCTAssertEqual(references.map { $0.embedding.values }, samples.map(\.values))
        XCTAssertEqual(references.map { $0.embedding.sourceFrameCount }, [6, 6, 6])
        XCTAssertTrue(DictionaryPronunciationReferences.make(profiles: [profile], hiddenSize: 4).isEmpty)
        let features = EncoderFeatureSequence(hiddenSize: 2, frameCount: 6, values: Array(repeating: [Float(1), 0], count: 6).flatMap { $0 })
        let matches = PronunciationEmbeddingMatcher.allMatches(prototypes: references.map(\.embedding), in: features, windowFrameCounts: [[6], [6], [6]])
        XCTAssertEqual(matches[0].first?.score, 1)
        XCTAssertTrue(matches[1].isEmpty && matches[2].isEmpty)
        let averaged = try XCTUnwrap(PronunciationEmbeddingMatcher.prototype(from: references.map(\.embedding)))
        XCTAssertTrue(
            PronunciationEmbeddingMatcher.allMatches(prototypes: [averaged], in: features, windowFrameCounts: [[6]])[0].isEmpty,
            "The old averaged center misses this valid individual example"
        )
        let result = ASRResult(
            text: "misheard",
            confidence: 0.8,
            duration: 0.48,
            processingTime: 0.1,
            tokenTimings: [TokenTiming(token: "misheard", tokenId: 1, startTime: 0, endTime: 0.48, confidence: 0.8)]
        )
        let hits = matches.enumerated().flatMap { index, hits in
            hits.map { PronunciationWindowMatch(prototypeIndex: index, score: $0.score, frameRange: $0.frameRange) }
        }
        XCTAssertEqual(FluidAudioProvider.applyPronunciationMatches(result: result, matches: hits, profiles: references.map(\.profile), labels: [id: "Target"]), "Target")
        let sameWord = hits + [PronunciationWindowMatch(prototypeIndex: 1, score: 0.99, frameRange: 0..<6)]
        XCTAssertEqual(
            FluidAudioProvider.applyPronunciationMatches(result: result, matches: sameWord, profiles: references.map(\.profile), labels: [id: "Target"]),
            "Target",
            "A second recording of the same word is not a competing word"
        )
        let otherID = UUID()
        let competitor = PronunciationDictionaryProfile(dictionaryEntryID: otherID, label: "Other", modelKey: profile.modelKey, hiddenSize: 2, enrollments: samples)
        let competingHits = hits + [PronunciationWindowMatch(prototypeIndex: 3, score: 0.99, frameRange: 0..<6)]
        let competingOutput = FluidAudioProvider.applyPronunciationMatches(
            result: result,
            matches: competingHits,
            profiles: references.map(\.profile) + [competitor],
            labels: [id: "Target", otherID: "Other"]
        )
        XCTAssertEqual(competingOutput, "misheard", "Competing words still require separation")
    }
}
#endif

extension DictationE2ETests {
    #if arch(arm64)
    func testSharedPronunciationFrameSelectionAndInvalidRanges() {
        let features = EncoderFeatureSequence(hiddenSize: 2, frameCount: 4, values: [1, 0, 0, 1, 1, 1, 0.5, 0.5])
        XCTAssertEqual(FluidAudioProvider.sharedPronunciationFrames(features, sampleRange: 1281..<2561)?.values, [0, 1, 1, 1])
        XCTAssertNil(FluidAudioProvider.sharedPronunciationFrames(features, sampleRange: -1..<100))
        XCTAssertNil(FluidAudioProvider.sharedPronunciationFrames(features, sampleRange: 0..<0))
        XCTAssertNil(FluidAudioProvider.sharedPronunciationFrames(features, sampleRange: 9000..<10_000))
    }

    func testSharedFeatureDictionaryCorpusReplay() async throws {
        guard let path = ProcessInfo.processInfo.environment["FLUIDVOICE_SHARED_DICTIONARY_FIXTURE"] else {
            throw XCTSkip("Set FLUIDVOICE_SHARED_DICTIONARY_FIXTURE to the private local regression corpus")
        }
        struct Archive: Decodable { let profiles: [PronunciationDictionaryProfile] }
        struct Job: Decodable { let id: String; let word: String; let path: String; let positive: Bool }
        let root = URL(fileURLWithPath: path)
        let jobs = try JSONDecoder().decode([Job].self, from: Data(contentsOf: root.appendingPathComponent("jobs.json")))
        let keys = [
            "DictionarySharedFeatureMatcherEnabled",
            "DictionaryTemporalMatcherEnabled",
            "DictionaryNegativeLearningEnabled",
            "DictionaryNegativeComparisonEnabled",
            "DictionaryPronunciationDebugCapture",
            "DictionaryEdgeMatchingEnabled",
        ]
        let previous = keys.map { UserDefaults.standard.object(forKey: $0) }
        defer { for (key, value) in zip(keys, previous) {
            UserDefaults.standard.set(value, forKey: key)
        } }
        for key in keys {
            UserDefaults.standard.set(false, forKey: key)
        }
        UserDefaults.standard.set(true, forKey: keys[0])
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("shared-dictionary-\(UUID())")
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = PronunciationDictionaryStore(fileURL: folder.appendingPathComponent("profiles.json"))
        var entries: [SettingsStore.CustomDictionaryEntry] = []
        for word in Set(jobs.map(\.word)).sorted() {
            let archive = try PropertyListDecoder().decode(Archive.self, from: Data(contentsOf: root.appendingPathComponent(word + ".plist")))
            let profile = try XCTUnwrap(archive.profiles.first)
            var enrollments = profile.enrollments
            for i in enrollments.indices {
                let id = try XCTUnwrap(enrollments[i].inspectionID)
                enrollments[i].pendingInspection = try PropertyListDecoder().decode(
                    DictionaryAudioInspection.self,
                    from: Data(contentsOf: root.appendingPathComponent(id.uuidString + ".plist"))
                )
            }
            try await store.upsert(dictionaryEntryID: profile.dictionaryEntryID, label: word, modelKey: profile.modelKey, enrollments: enrollments)
            entries.append(.init(id: profile.dictionaryEntryID, triggers: [], replacement: word))
        }
        let savedProfiles = await store.allProfiles()
        let existingProfile = try XCTUnwrap(savedProfiles.first)
        do {
            try await store.upsert(
                dictionaryEntryID: existingProfile.dictionaryEntryID,
                label: "MustNotSave",
                modelKey: existingProfile.modelKey,
                enrollments: existingProfile.enrollments,
                canPersist: { false }
            )
            XCTFail("Disabled pending save must fail")
        } catch is CancellationError {}
        let profilesAfterRejectedSave = await store.allProfiles()
        XCTAssertEqual(profilesAfterRejectedSave.map(\.label), savedProfiles.map(\.label), "Rejecting a pending save preserves existing voice profiles")
        let provider = FluidAudioProvider(
            modelOverride: .parakeetTDTv2,
            configureWordBoosting: false,
            enhancementOptions: .init(experimentalUnifiedFinalEnabled: false, pronunciationMatchingEnabled: true, customDictionaryEntries: entries),
            pronunciationStore: store
        )
        DictionaryMatcherExperiment.setEnabled(false)
        try await provider.prepare()
        XCTAssertNil(provider.pronunciationReferencePreparationTask, "Off must not schedule reference encoding")
        XCTAssertFalse(provider.pronunciationReferencesReady)
        let savedEntries = SettingsStore.shared.customDictionaryEntries
        defer { SettingsStore.shared.customDictionaryEntries = savedEntries }
        SettingsStore.shared.customDictionaryEntries = [.init(triggers: ["test replacement key"], replacement: "ReplacementValue")]
        for enabled in [false, true, false] {
            UserDefaults.standard.set(enabled, forKey: keys[0])
            XCTAssertEqual(ASRService.applyCustomDictionary("test replacement key"), "ReplacementValue", "Text rules work across pronunciation toggles")
        }
        // Master off must defeat saved profiles and every legacy audio switch.
        for key in keys {
            UserDefaults.standard.set(true, forKey: key)
        }
        UserDefaults.standard.set(false, forKey: keys[0])
        let probe = try XCTUnwrap(jobs.first { $0.positive })
        let pcm = try Data(contentsOf: URL(fileURLWithPath: probe.path)).withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        let plain = FluidAudioProvider(
            modelOverride: .parakeetTDTv2,
            configureWordBoosting: false,
            enhancementOptions: .init(experimentalUnifiedFinalEnabled: false, pronunciationMatchingEnabled: false, customDictionaryEntries: []),
            pronunciationStore: store
        )
        try await plain.prepare()
        let baseline = try await plain.transcribeFinal(pcm)
        let disabled = try await provider.transcribeFinal(pcm)
        XCTAssertEqual(disabled.text, baseline.text, "Off must preserve ordinary recognition despite saved profiles")
        XCTAssertNil(disabled.dictionaryLearningAlignment, "Off must not retain pronunciation learning alignment")
        let spellingOnly = try await provider.transcribeDictionaryTraining(pcm, capturePronunciation: true)
        XCTAssertFalse(spellingOnly.text.isEmpty, "Off must still transcribe spelling examples")
        XCTAssertNil(spellingOnly.pronunciationEnrollment, "Off must reject voice enrollment")
        for key in keys {
            UserDefaults.standard.set(false, forKey: key)
        }
        DictionaryMatcherExperiment.setEnabled(true)
        provider.resetStreamingPreviewCache()
        XCTAssertFalse(provider.pronunciationReferencesReady, "Start with an unwarmed provider")
        let cold = try await provider.transcribeFinal(pcm)
        XCTAssertEqual(cold.text, baseline.text, "Cold cache misses skip acoustic matching instead of encoding references during final matching")
        provider.resetStreamingPreviewCache()
        _ = try await provider.transcribeStreaming(Array(pcm.prefix(32_000)))
        let warmGeneration = DictionaryMatcherExperiment.generation
        if let preparation = provider.pronunciationReferencePreparationTask {
            let finished = expectation(description: "Production pronunciation reference preparation completes")
            let waiter = Task { await preparation.value; finished.fulfill() }
            await fulfillment(of: [finished], timeout: 30)
            waiter.cancel()
        }
        XCTAssertEqual(DictionaryMatcherExperiment.generation, warmGeneration, "Readiness must belong to this master-switch generation")
        XCTAssertTrue(provider.pronunciationReferencesReady, "Accuracy replay requires all production references prepared")
        provider.resetStreamingPreviewCache()
        var falsePositives: [String] = [], falseNegatives: [String] = []
        var longFalsePositives: [String] = [], longFalseNegatives: [String] = []
        for job in jobs {
            let samples = try Data(contentsOf: URL(fileURLWithPath: job.path)).withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
            provider.resetStreamingPreviewCache()
            let result = try await provider.transcribeFinal(samples)
            let accepted = result.text.contains(job.word)
            if accepted, !job.positive { falsePositives.append(job.id) }
            if !accepted, job.positive { falseNegatives.append(job.id) }
            print("SHARED_CORPUS id=\(job.id) positive=\(job.positive) accepted=\(accepted)")
            if job.id == "page" { XCTAssertFalse(accepted, "Page must remain unchanged") }
            do {
                let long = Array(repeating: samples, count: max(3, 480_000 / samples.count + 1)).flatMap { $0 }
                provider.resetStreamingPreviewCache()
                for end in stride(from: 32_000, to: long.count - 16_000, by: 32_000) {
                    if let start = provider.incrementalPreviewDeltaStart(totalSampleCount: end) {
                        _ = try await provider.transcribeStreamingDelta(Array(long[start..<end]), totalSampleCount: end)
                    } else { _ = try await provider.transcribeStreaming(Array(long.prefix(end))) }
                }
                let stop = ProcessInfo.processInfo.systemUptime
                let finalized = try await provider.transcribeFinal(long)
                print("SHARED_LONG id=\(job.id) stopMs=\((ProcessInfo.processInfo.systemUptime - stop) * 1000)")
                let longAccepted = finalized.text.contains(job.word)
                if longAccepted, !job.positive { longFalsePositives.append(job.id) }
                if !longAccepted, job.positive { longFalseNegatives.append(job.id) }
                print("SHARED_LONG_DECISION id=\(job.id) positive=\(job.positive) accepted=\(longAccepted)")
                if job.id == "page" { XCTAssertFalse(longAccepted, "Page must remain rejected in longer recordings") }
            }
        }
        print("SHARED_CORPUS fp=\(falsePositives) fn=\(falseNegatives)")
        print("SHARED_LONG_CORPUS fp=\(longFalsePositives) fn=\(longFalseNegatives)")
        XCTAssertTrue(falseNegatives.isEmpty)
        XCTAssertLessThanOrEqual(falsePositives.count, 3)
        XCTAssertTrue(longFalseNegatives.isEmpty)
        XCTAssertLessThanOrEqual(longFalsePositives.count, 5)
    }
    #endif
}

extension DictationE2ETests {
    private func stampFrames(_ rows: [Int], hidden: Int = 8) -> DictionaryMatchFrames {
        var values: [Float] = []
        for row in rows {
            var frame = [Float](repeating: 0.05, count: hidden)
            frame[row] = 1
            values += frame
        }
        return DictionaryMatchFrames(hiddenSize: hidden, values: values)
    }

    func testStampMatcherFindsWordSaidSlowerInsideSentence() {
        let word = self.stampFrames([0, 1, 2, 3, 4, 5])
        let sentence = self.stampFrames([6, 7, 6, 7, 6] + [0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5] + [7, 6, 7, 6, 7])
        let hits = DictionaryStampMatcher.hits(references: [word], in: sentence)
        XCTAssertEqual(hits.count, 1)
        // Either copy of a repeated frame is an equally exact match at the edges.
        XCTAssertTrue((5...6).contains(hits.first?.frames.lowerBound ?? -1))
        XCTAssertTrue((16...17).contains(hits.first?.frames.upperBound ?? -1))
        XCTAssertLessThan(hits.first?.distance ?? 1, 0.05)
    }

    func testStampMatcherIgnoresSentenceWithoutTheWord() {
        let word = self.stampFrames([0, 1, 2, 3, 4, 5])
        let sentence = self.stampFrames([6, 7, 6, 7, 6, 7, 6, 7, 6, 7])
        XCTAssertTrue(DictionaryStampMatcher.hits(references: [word], in: sentence).isEmpty)
    }

    func testStampMatcherFindsEachOccurrenceOnce() {
        let word = self.stampFrames([0, 1, 2, 3])
        let sentence = self.stampFrames([6, 0, 1, 2, 3, 7, 6, 7, 0, 1, 2, 3, 6])
        let hits = DictionaryStampMatcher.hits(references: [word], in: sentence)
        XCTAssertEqual(hits.map(\.frames).sorted { $0.lowerBound < $1.lowerBound }, [1..<5, 8..<12])
    }

    func testStampMatcherRejectsMismatchedOrInvalidInput() {
        let word = self.stampFrames([0, 1, 2, 3])
        XCTAssertTrue(DictionaryStampMatcher.hits(references: [word], in: self.stampFrames([0, 1, 2, 3], hidden: 9)).isEmpty)
        XCTAssertTrue(DictionaryStampMatcher.hits(references: [], in: self.stampFrames([0, 1, 2, 3])).isEmpty)
        XCTAssertTrue(DictionaryStampMatcher.hits(references: [word], in: DictionaryMatchFrames(hiddenSize: 8, values: [])).isEmpty)
    }

    func testWordRangeDropsSilenceAndKeepsFinalPop() {
        let rate = 16_000
        var samples = [Float](repeating: 0.0005, count: rate / 2)
        samples += (0..<(rate * 6 / 10)).map { Float(sin(Double($0) * 0.2) * 0.3) }
        samples += [Float](repeating: 0.0005, count: rate * 8 / 100)
        samples += (0..<(rate * 3 / 100)).map { Float(sin(Double($0) * 1.3) * 0.05) }
        samples += [Float](repeating: 0.0005, count: rate / 2)
        // Recognizer word times are loose: they start early and end before the final pop.
        let words = [DictionaryAudioInspection.Word(text: "Grasel", start: 0.40, end: 0.80), .init(text: "Wump", start: 0.80, end: 1.0)]
        let range = DictionaryPronunciationExperiment.wordRange(samples, words: words)
        XCTAssertNotNil(range)
        let start = Double(range?.lowerBound ?? 0) / Double(rate)
        let end = Double(range?.upperBound ?? 0) / Double(rate)
        XCTAssertEqual(start, 0.47, accuracy: 0.02, "Leading silence is dropped")
        XCTAssertGreaterThanOrEqual(end, 1.21, "The final pop after a short gap is kept")
        XCTAssertLessThan(end, 1.30, "Trailing silence is dropped")
        XCTAssertNil(DictionaryPronunciationExperiment.wordRange(samples, words: []))
    }
}

extension DictationE2ETests {
    func testSpokenFramesDropPausesInsideASlowlySpokenWord() {
        let loud = (0..<1280).map { Float(sin(Double($0) * 0.3) * 0.2) }
        let quiet = [Float](repeating: 0.0005, count: 1280)
        let samples = loud + loud + quiet + quiet + loud + loud
        XCTAssertEqual(DictionaryPronunciationExperiment.spokenFrames(samples, frames: 0..<6), [0, 1, 4, 5])
        // Too little speech to trust: keep every frame rather than an almost empty reference.
        XCTAssertEqual(DictionaryPronunciationExperiment.spokenFrames(loud + quiet + quiet, frames: 0..<3), [0, 1, 2])
    }
}

extension DictationE2ETests {
    func testTextClaimedCoversSavedSpellingsAndCorrectWords() {
        let entry = SettingsStore.CustomDictionaryEntry(triggers: ["sneak them"], replacement: "Snigdham")
        let words = ["What", "is", "sneak", "them?", "Snigdham", "said"]
        XCTAssertEqual(DictionaryAudioSpan.textClaimed(words: words, entries: [entry]), [2, 3, 4])
        XCTAssertTrue(DictionaryAudioSpan.textClaimed(words: words, entries: []).isEmpty)
    }

    func testAudioSpanReplacesWholeMishearingButNotNeighbours() {
        let targets = ["Snigdham", "snick them"]
        // The match touched only "them"; the run grows to the whole mishearing.
        XCTAssertEqual(DictionaryAudioSpan.span(words: ["What", "do", "you", "mean", "by", "sneak", "them"], touched: [6], claimed: [], targets: targets), 5...6)
        // The match spilled onto "is"; the run drops it and takes "Snick" instead.
        XCTAssertEqual(DictionaryAudioSpan.span(words: ["Snick", "them", "is", "a", "weird", "name"], touched: [1, 2], claimed: [], targets: targets), 0...1)
        // A new single-word spelling stays a single word.
        XCTAssertEqual(DictionaryAudioSpan.span(words: ["Who", "the", "fuck", "is", "Nickdom?"], touched: [4], claimed: [], targets: targets), 4...4)
    }

    func testAudioSpanNeverTouchesWordsTheTextLayerOwns() {
        let words = ["Snick", "them", "met", "Snick", "them"]
        XCTAssertNil(DictionaryAudioSpan.span(words: words, touched: [3, 4], claimed: [3, 4], targets: ["Snigdham"]))
        // The same word said twice: the text layer owns one, the audio match may still take the other.
        XCTAssertEqual(DictionaryAudioSpan.span(words: words, touched: [0, 1], claimed: [3, 4], targets: ["Snigdham"]), 0...1)
        XCTAssertNil(DictionaryAudioSpan.span(words: words, touched: [], claimed: [], targets: ["Snigdham"]))
    }

    #if arch(arm64)
    func testRecordedWordMatchLeavesSavedSpellingsToTheTextLayer() {
        let id = UUID()
        let profile = PronunciationDictionaryProfile(dictionaryEntryID: id, label: "Snigdham", modelKey: "v3", hiddenSize: 1, enrollments: [])
        let result = ASRResult(text: "what do you mean by sneak them", confidence: 1, duration: 3, processingTime: 0, tokenTimings: [
            TokenTiming(token: "▁what", tokenId: 1, startTime: 0.16, endTime: 0.40, confidence: 1),
            TokenTiming(token: "▁do", tokenId: 2, startTime: 0.40, endTime: 0.56, confidence: 1),
            TokenTiming(token: "▁you", tokenId: 3, startTime: 0.56, endTime: 0.64, confidence: 1),
            TokenTiming(token: "▁mean", tokenId: 4, startTime: 0.64, endTime: 0.80, confidence: 1),
            TokenTiming(token: "▁by", tokenId: 5, startTime: 0.80, endTime: 0.96, confidence: 1),
            TokenTiming(token: "▁sneak", tokenId: 6, startTime: 0.96, endTime: 1.44, confidence: 1),
            TokenTiming(token: "▁them", tokenId: 7, startTime: 1.44, endTime: 1.60, confidence: 1),
        ])
        // The stamp match covers only the end of the word, as recorded in the app (frames 15-20).
        let hit = PronunciationWindowMatch(prototypeIndex: 0, score: 0.94, frameRange: 15..<20)
        let temporal: Set<FluidAudioProvider.TemporalMatchKey> = [.init(prototypeIndex: 0, frameRange: 15..<20)]
        let unknownSpelling = SettingsStore.CustomDictionaryEntry(id: id, triggers: ["snick them"], replacement: "Snigdham")
        XCTAssertEqual(
            FluidAudioProvider.applyPronunciationMatches(result: result, matches: [hit], profiles: [profile], labels: [id: "Snigdham"], temporalMatches: temporal, entries: [unknownSpelling]),
            "what do you mean by Snigdham"
        )
        // A saved spelling already covers it: the audio layer leaves the text for the text layer.
        let knownSpelling = SettingsStore.CustomDictionaryEntry(id: id, triggers: ["sneak them"], replacement: "Snigdham")
        XCTAssertEqual(
            FluidAudioProvider.applyPronunciationMatches(result: result, matches: [hit], profiles: [profile], labels: [id: "Snigdham"], temporalMatches: temporal, entries: [knownSpelling]),
            result.text
        )
    }
    #endif
}

extension DictationE2ETests {
    private func voiceLearner(
        entries: [SettingsStore.CustomDictionaryEntry],
        saved: @escaping ([SettingsStore.CustomDictionaryEntry]) -> Void,
        canWrite: @escaping () -> Bool = { true }
    ) -> DictionaryVoiceSpellingLearner {
        DictionaryVoiceSpellingLearner(window: .milliseconds(50), isEnabled: { true }, canWrite: canWrite, load: { entries }, save: saved)
    }

    func testLearnedVoiceSpellingReachesAnOpenDictionaryPage() async throws {
        let store = SettingsStore.shared
        let previous = store.customDictionaryEntries
        defer {
            store.customDictionaryEntries = previous
            ASRService.invalidateDictionaryCache()
        }
        let entry = SettingsStore.CustomDictionaryEntry(triggers: ["snick them"], replacement: "Snigdham")
        store.customDictionaryEntries = [entry]
        var notices: [Notification.Name] = []
        let center = NotificationCenter.default
        let subscription = center.publisher(for: .dictionaryReplacementsDidChange)
            .merge(with: center.publisher(for: .parakeetVocabularyDidChange))
            .sink { notices.append($0.name) }
        defer { subscription.cancel() }
        let learner = DictionaryVoiceSpellingLearner(window: .milliseconds(50), isEnabled: { true }, canWrite: { true })
        learner.propose([DictionaryVoiceSpelling(entryID: entry.id, label: "Snigdham", spelling: "Nickdom?")])
        try await self.waitForSpellingDecisions(learner)
        XCTAssertEqual(store.customDictionaryEntries.first?.triggers, ["snick them", "nickdom"])
        XCTAssertEqual(notices, [.dictionaryReplacementsDidChange], "The page reloads its list, the speech engine does not restart")
    }

    private func waitForSpellingDecisions(_ learner: DictionaryVoiceSpellingLearner, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while learner.pendingCount > 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(learner.pendingCount, 0, "The spelling decision did not finish", file: file, line: line)
    }

    func testVoiceSpellingIsSavedWhenTheUserKeepsTheReplacement() async throws {
        let entry = SettingsStore.CustomDictionaryEntry(triggers: ["snick them"], replacement: "Snigdham")
        var saves: [[SettingsStore.CustomDictionaryEntry]] = []
        let learner = self.voiceLearner(entries: [entry]) { saves.append($0) }
        learner.propose([DictionaryVoiceSpelling(entryID: entry.id, label: "Snigdham", spelling: "Nickdom?")])
        try await self.waitForSpellingDecisions(learner)
        XCTAssertEqual(saves.first?.first?.triggers, ["snick them", "nickdom"])
        XCTAssertEqual(saves.first?.first?.id, entry.id, "The same dictionary word gains the spelling")
    }

    func testVoiceSpellingIsDroppedWhenTheUserEditsTheWord() async throws {
        let entry = SettingsStore.CustomDictionaryEntry(triggers: [], replacement: "Snigdham")
        var saves: [[SettingsStore.CustomDictionaryEntry]] = []
        let learner = self.voiceLearner(entries: [entry]) { saves.append($0) }
        learner.propose([DictionaryVoiceSpelling(entryID: entry.id, label: "Snigdham", spelling: "Nickdom")])
        learner.reject(editedText: "Snigdham")
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(saves.isEmpty)
        XCTAssertEqual(learner.pendingCount, 0)
    }

    func testVoiceSpellingNeverLearnsCommonWordsTheWordItselfOrForAChangedEntry() async throws {
        let entry = SettingsStore.CustomDictionaryEntry(triggers: [], replacement: "Snigdham")
        XCTAssertFalse(DictionaryVoiceSpellingLearner.isLearnable(.init(entryID: entry.id, label: "Snigdham", spelling: "the")))
        XCTAssertFalse(DictionaryVoiceSpellingLearner.isLearnable(.init(entryID: entry.id, label: "Snigdham", spelling: "snigdham.")))
        var saves: [[SettingsStore.CustomDictionaryEntry]] = []
        let renamed = SettingsStore.CustomDictionaryEntry(id: entry.id, triggers: [], replacement: "Snigdha")
        let learner = self.voiceLearner(entries: [renamed]) { saves.append($0) }
        learner.propose([DictionaryVoiceSpelling(entryID: entry.id, label: "Snigdham", spelling: "Nickdom")])
        try await self.waitForSpellingDecisions(learner)
        XCTAssertTrue(saves.isEmpty, "A renamed word must not inherit a spelling learned for its old name")
    }
}

#if arch(arm64)
extension DictationE2ETests {
    func testGreyZoneVoiceMatchNeedsTheWordsToLookLikeTheWord() {
        let id = UUID()
        let profile = PronunciationDictionaryProfile(dictionaryEntryID: id, label: "Snigdham", modelKey: "v3", hiddenSize: 1, enrollments: [])
        let entry = SettingsStore.CustomDictionaryEntry(id: id, triggers: ["snick them"], replacement: "Snigdham")
        func result(_ a: String, _ b: String) -> ASRResult {
            ASRResult(text: "what do you mean by \(a) \(b)", confidence: 1, duration: 3, processingTime: 0, tokenTimings: [
                TokenTiming(token: "▁what", tokenId: 1, startTime: 0.16, endTime: 0.40, confidence: 1),
                TokenTiming(token: "▁do", tokenId: 2, startTime: 0.40, endTime: 0.56, confidence: 1),
                TokenTiming(token: "▁you", tokenId: 3, startTime: 0.56, endTime: 0.64, confidence: 1),
                TokenTiming(token: "▁mean", tokenId: 4, startTime: 0.64, endTime: 0.80, confidence: 1),
                TokenTiming(token: "▁by", tokenId: 5, startTime: 0.80, endTime: 0.96, confidence: 1),
                TokenTiming(token: "▁\(a)", tokenId: 6, startTime: 0.96, endTime: 1.44, confidence: 1),
                TokenTiming(token: "▁\(b)", tokenId: 7, startTime: 1.44, endTime: 1.60, confidence: 1),
            ])
        }
        let temporal: Set<FluidAudioProvider.TemporalMatchKey> = [.init(prototypeIndex: 0, frameRange: 15..<20)]
        // Distance 0.17: past the sure cutoff, inside the grey zone.
        let grey = PronunciationWindowMatch(prototypeIndex: 0, score: 0.83, frameRange: 15..<20)
        let lookalike = result("sneak", "them")
        XCTAssertEqual(
            FluidAudioProvider.applyPronunciationMatches(result: lookalike, matches: [grey], profiles: [profile], labels: [id: "Snigdham"], temporalMatches: temporal, entries: [entry]),
            "what do you mean by Snigdham"
        )
        let unrelated = result("banana", "bread")
        XCTAssertEqual(
            FluidAudioProvider.applyPronunciationMatches(result: unrelated, matches: [grey], profiles: [profile], labels: [id: "Snigdham"], temporalMatches: temporal, entries: [entry]),
            unrelated.text,
            "A grey-zone sound match must not replace words that look nothing like the word"
        )
        // Distance 0.10: sure enough on sound alone.
        let sure = PronunciationWindowMatch(prototypeIndex: 0, score: 0.90, frameRange: 15..<20)
        XCTAssertEqual(
            FluidAudioProvider.applyPronunciationMatches(result: unrelated, matches: [sure], profiles: [profile], labels: [id: "Snigdham"], temporalMatches: temporal, entries: [entry]),
            "what do you mean by Snigdham"
        )
    }
}
#endif

extension DictationE2ETests {
    func testBuiltInDictionaryAppliesWithoutUserEntriesAndUserSpellingsWin() {
        defer { ASRService.invalidateDictionaryCache() }
        self.withRestoredDefaults(keys: [self.customDictionaryEntriesKey]) {
            SettingsStore.shared.customDictionaryEntries = []
            ASRService.invalidateDictionaryCache()
            XCTAssertEqual(
                ASRService.applyCustomDictionary("Ask claud to log it in post hoc for \(AppBrand.appName.lowercased())."),
                "Ask Claude to log it in PostHog for \(AppBrand.appName)."
            )

            // A user mapping for the same spelling replaces the built-in one.
            SettingsStore.shared.customDictionaryEntries = [SettingsStore.CustomDictionaryEntry(triggers: ["post hoc"], replacement: "post hoc")]
            ASRService.invalidateDictionaryCache()
            XCTAssertEqual(ASRService.applyCustomDictionary("an analysis done post hoc"), "an analysis done post hoc")
            XCTAssertEqual(ASRService.applyCustomDictionary("ask claud"), "ask Claude", "Other built-ins still apply")
        }
    }
}

extension DictationE2ETests {
    func testUserPhraseOverridesOnlyTheBuiltInOccurrencesItCovers() {
        defer { ASRService.invalidateDictionaryCache() }
        self.withRestoredDefaults(keys: [self.customDictionaryEntriesKey]) {
            SettingsStore.shared.customDictionaryEntries = [.init(triggers: ["post hoc analysis"], replacement: "post hoc analysis")]
            ASRService.invalidateDictionaryCache()
            XCTAssertEqual(
                ASRService.applyCustomDictionary("🙂 post hoc analysis; log it in post hoc for \(AppBrand.appName.lowercased())."),
                "🙂 post hoc analysis; log it in PostHog for \(AppBrand.appName)."
            )
        }
    }

    func testUserReplacementAndCanonicalSpellingWinOverBuiltIns() {
        defer { ASRService.invalidateDictionaryCache() }
        self.withRestoredDefaults(keys: [self.customDictionaryEntriesKey]) {
            SettingsStore.shared.customDictionaryEntries = [.init(triggers: ["my spelling"], replacement: "clawed")]
            ASRService.invalidateDictionaryCache()
            XCTAssertEqual(ASRService.applyCustomDictionary("my spelling; clawed; claud"), "clawed; clawed; Claude")

            SettingsStore.shared.customDictionaryEntries = [.init(triggers: ["hoc"], replacement: "HOC")]
            ASRService.invalidateDictionaryCache()
            XCTAssertEqual(ASRService.applyCustomDictionary("post hoc; claud"), "post HOC; Claude")
        }
    }

    func testUserRulesCanOverrideTheResultOfABuiltInCorrection() {
        defer { ASRService.invalidateDictionaryCache() }
        self.withRestoredDefaults(keys: [self.customDictionaryEntriesKey]) {
            SettingsStore.shared.customDictionaryEntries = [.init(triggers: ["Claude Code"], replacement: "My Assistant")]
            ASRService.invalidateDictionaryCache()
            XCTAssertEqual(ASRService.applyCustomDictionary("open claud code and \(AppBrand.appName.lowercased())"), "open My Assistant and \(AppBrand.appName)")
        }
    }

    func testOverlappingUserPhrasesBothStayProtectedFromBuiltIns() {
        defer { ASRService.invalidateDictionaryCache() }
        self.withRestoredDefaults(keys: [self.customDictionaryEntriesKey]) {
            SettingsStore.shared.customDictionaryEntries = [
                .init(triggers: ["first phrase"], replacement: "post hoc analysis"),
                .init(triggers: ["second phrase"], replacement: "analysis claud"),
            ]
            ASRService.invalidateDictionaryCache()
            XCTAssertEqual(ASRService.applyCustomDictionary("post hoc analysis claud; claud"), "post hoc analysis claud; Claude")
        }
    }

    func testRemovingUserRulesRestoresBuiltInDefaultsAfterCacheInvalidation() {
        defer { ASRService.invalidateDictionaryCache() }
        self.withRestoredDefaults(keys: [self.customDictionaryEntriesKey]) {
            SettingsStore.shared.customDictionaryEntries = [.init(triggers: ["post hoc analysis"], replacement: "post hoc analysis")]
            ASRService.invalidateDictionaryCache()
            XCTAssertEqual(ASRService.applyCustomDictionary("post hoc analysis"), "post hoc analysis")
            SettingsStore.shared.customDictionaryEntries = []
            ASRService.invalidateDictionaryCache()
            XCTAssertEqual(ASRService.applyCustomDictionary("post hoc analysis"), "PostHog analysis")
        }
    }

    func testPendingVoiceLearningYieldsToANewerManualRule() async throws {
        let target = SettingsStore.CustomDictionaryEntry(triggers: [], replacement: "Snigdham")
        var entries = [target]
        var saves: [[SettingsStore.CustomDictionaryEntry]] = []
        let learner = DictionaryVoiceSpellingLearner(
            window: .milliseconds(50),
            isEnabled: { true },
            canWrite: { true },
            load: { entries },
            save: { saves.append($0) }
        )
        defer { learner.cancelAll() }
        learner.propose([.init(entryID: target.id, label: "Snigdham", spelling: "Nickdom?")])
        entries.append(.init(triggers: ["NICKDOM"], replacement: "Nick Dom"))
        try await self.waitForSpellingDecisions(learner)
        XCTAssertTrue(saves.isEmpty)
    }

    func testVoiceLearningDoesNotClaimAnotherUsersCanonicalWordOrPhrase() async throws {
        let target = SettingsStore.CustomDictionaryEntry(triggers: [], replacement: "Snigdham")
        let manual = SettingsStore.CustomDictionaryEntry(triggers: ["nick dome"], replacement: "Nickdom")
        var saves: [[SettingsStore.CustomDictionaryEntry]] = []
        let learner = self.voiceLearner(entries: [target, manual]) { saves.append($0) }
        defer { learner.cancelAll() }
        learner.propose([
            .init(entryID: target.id, label: "Snigdham", spelling: "Nickdom"),
            .init(entryID: target.id, label: "Snigdham", spelling: "nick dome now"),
        ])
        try await self.waitForSpellingDecisions(learner)
        XCTAssertTrue(saves.isEmpty)
    }

    func testVoiceLearningCanStillSaveAnUnclaimedSpellingWithOtherUserRules() async throws {
        let target = SettingsStore.CustomDictionaryEntry(triggers: [], replacement: "Snigdham")
        let other = SettingsStore.CustomDictionaryEntry(triggers: ["cloud"], replacement: "Claude")
        var saves: [[SettingsStore.CustomDictionaryEntry]] = []
        let learner = self.voiceLearner(entries: [target, other]) { saves.append($0) }
        defer { learner.cancelAll() }
        learner.propose([.init(entryID: target.id, label: "Snigdham", spelling: "Nickdom")])
        try await self.waitForSpellingDecisions(learner)
        XCTAssertEqual(saves.count, 1)
        XCTAssertEqual(saves.first?.first?.triggers, ["nickdom"])
        XCTAssertEqual(saves.first?.last, other)
    }
}

#if arch(arm64)
extension DictationE2ETests {
    func testExpandedTemporalMatchKeepsItsCorrectionEvidence() {
        let id = UUID()
        let profile = PronunciationDictionaryProfile(dictionaryEntryID: id, label: "Snigdham", modelKey: "v3", hiddenSize: 1, enrollments: [])
        let result = ASRResult(text: "what do you mean by sneak them", confidence: 1, duration: 3, processingTime: 0, tokenTimings: [
            TokenTiming(token: "▁what", tokenId: 1, startTime: 0.16, endTime: 0.40, confidence: 1),
            TokenTiming(token: "▁do", tokenId: 2, startTime: 0.40, endTime: 0.56, confidence: 1),
            TokenTiming(token: "▁you", tokenId: 3, startTime: 0.56, endTime: 0.64, confidence: 1),
            TokenTiming(token: "▁mean", tokenId: 4, startTime: 0.64, endTime: 0.80, confidence: 1),
            TokenTiming(token: "▁by", tokenId: 5, startTime: 0.80, endTime: 0.96, confidence: 1),
            TokenTiming(token: "▁sneak", tokenId: 6, startTime: 0.96, endTime: 1.44, confidence: 1),
            TokenTiming(token: "▁them", tokenId: 7, startTime: 1.44, endTime: 1.60, confidence: 1),
        ])
        let hit = PronunciationWindowMatch(prototypeIndex: 0, score: 0.94, frameRange: 18..<20)
        let evidence = DictionaryAcousticEvidence(
            id: UUID(),
            entryID: id,
            label: "Snigdham",
            profileKey: "fixture",
            modelKey: "v3",
            sourceWordRange: 6..<7,
            frames: .init(hiddenSize: 1, values: [1, 2]),
            matchFrameRange: hit.frameRange
        )
        var accepted: [DictionaryAcousticEvidence] = []
        let text = FluidAudioProvider.applyPronunciationMatches(
            result: result,
            matches: [hit],
            profiles: [profile],
            labels: [id: "Snigdham"],
            temporalMatches: [.init(prototypeIndex: 0, frameRange: hit.frameRange)],
            entries: [.init(id: id, triggers: ["snick them"], replacement: "Snigdham")],
            onAccepted: { entryID, label, range, frames in
                accepted += FluidAudioProvider.acceptedAcousticEvidence(
                    [evidence],
                    entryID: entryID,
                    label: label,
                    wordRange: range,
                    frameRange: frames
                )
            }
        )
        XCTAssertEqual(text, "what do you mean by Snigdham")
        XCTAssertEqual(accepted.count, 1)
        XCTAssertEqual(accepted.first?.sourceWordRange, 5..<7)
    }
}
#endif

extension DictationE2ETests {
    func testVoiceSpellingObservationCoversConfirmationAndEditDebounce() {
        XCTAssertGreaterThan(
            AutomaticDictionaryCorrectionTracker.observationDuration(hasVoiceSpellings: true),
            DictionaryVoiceSpellingLearner.confirmationWindow
        )
        XCTAssertEqual(AutomaticDictionaryCorrectionTracker.observationDuration(hasVoiceSpellings: false), .seconds(30))
        let now = Date(timeIntervalSince1970: 1000)
        XCTAssertEqual(AutomaticDictionaryCorrectionTracker.observationDuration(
            hasVoiceSpellings: false, originalAudioExpiresAt: now.addingTimeInterval(DictionaryLearningRecording.lifetime), now: now
        ), .seconds(DictionaryLearningRecording.lifetime))
        XCTAssertEqual(AutomaticDictionaryCorrectionTracker.observationDuration(
            hasVoiceSpellings: false, originalAudioExpiresAt: now.addingTimeInterval(50), now: now
        ), .seconds(50))
        XCTAssertEqual(AutomaticDictionaryCorrectionTracker.observationDuration(
            hasVoiceSpellings: false, originalAudioExpiresAt: now.addingTimeInterval(-1), now: now
        ), .zero)
        XCTAssertEqual(AutomaticDictionaryCorrectionTracker.observationDuration(
            hasVoiceSpellings: false, originalAudioExpiresAt: now.addingTimeInterval(1000), now: now
        ), .seconds(DictionaryLearningRecording.lifetime))
    }

    func testEndingObservationCancelsOnlyThatRecordingsUnconfirmedSpellings() async throws {
        let first = SettingsStore.CustomDictionaryEntry(triggers: [], replacement: "Snigdham")
        let second = SettingsStore.CustomDictionaryEntry(triggers: [], replacement: "Velora")
        let firstRecording = UUID()
        let secondRecording = UUID()
        var entries = [first, second]
        var saves = 0
        let learner = DictionaryVoiceSpellingLearner(
            window: .milliseconds(50),
            isEnabled: { true },
            canWrite: { true },
            load: { entries },
            save: { entries = $0; saves += 1 }
        )
        defer { learner.cancelAll() }
        learner.propose([.init(entryID: first.id, label: first.replacement, spelling: "Nickdom")], recordingID: firstRecording)
        learner.propose([.init(entryID: second.id, label: second.replacement, spelling: "velorra")], recordingID: secondRecording)
        learner.cancel(recordingID: firstRecording)
        learner.cancel(recordingID: firstRecording)
        XCTAssertEqual(learner.pendingCount, 1)
        try await self.waitForSpellingDecisions(learner)
        XCTAssertEqual(saves, 1)
        XCTAssertTrue(entries[0].triggers.isEmpty)
        XCTAssertEqual(entries[1].triggers, ["velorra"])
    }

    func testEndingObservationCannotSaveARuleWhileWaitingForCaptureToFinish() async throws {
        let entry = SettingsStore.CustomDictionaryEntry(triggers: [], replacement: "Snigdham")
        let recordingID = UUID()
        var canWrite = false
        var saves = 0
        let learner = self.voiceLearner(entries: [entry], saved: { _ in saves += 1 }, canWrite: { canWrite })
        defer { learner.cancelAll() }
        learner.propose([.init(entryID: entry.id, label: entry.replacement, spelling: "Nickdom")], recordingID: recordingID)
        try await Task.sleep(for: .milliseconds(100))
        learner.cancel(recordingID: recordingID)
        canWrite = true
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(learner.pendingCount, 0)
        XCTAssertEqual(saves, 0)
    }
}

#if arch(arm64)
extension DictationE2ETests {
    func testCorrectionEvidenceAlignsBothGrowingAndShrinkingWordRangesWithoutMixingHits() {
        let id = UUID()
        let chosen = DictionaryAcousticEvidence(
            id: UUID(),
            entryID: id,
            label: "Name",
            profileKey: "profile",
            modelKey: "v3",
            sourceWordRange: 1..<3,
            frames: .init(hiddenSize: 1, values: [1, 2]),
            matchFrameRange: 4..<6
        )
        let otherHit = DictionaryAcousticEvidence(
            id: UUID(),
            entryID: id,
            label: "Name",
            profileKey: "profile",
            modelKey: "v3",
            sourceWordRange: 1..<3,
            frames: .init(hiddenSize: 1, values: [3, 4]),
            matchFrameRange: 8..<10
        )
        let otherWord = DictionaryAcousticEvidence(
            id: UUID(),
            entryID: UUID(),
            label: "Other",
            profileKey: "other",
            modelKey: "v3",
            sourceWordRange: 1..<3,
            frames: .init(hiddenSize: 1, values: [5, 6]),
            matchFrameRange: 4..<6
        )
        for finalRange in [1..<2, 0..<4] {
            let result = FluidAudioProvider.acceptedAcousticEvidence(
                [chosen, otherHit, otherWord],
                entryID: id,
                label: "Name's",
                wordRange: finalRange,
                frameRange: 4..<6
            )
            XCTAssertEqual(result.count, 1)
            XCTAssertEqual(result.first?.id, chosen.id)
            XCTAssertEqual(result.first?.sourceWordRange, finalRange)
            XCTAssertEqual(result.first?.label, "Name's")
            XCTAssertEqual(result.first?.frames.values, chosen.frames.values)
            XCTAssertEqual(result.first?.profileKey, chosen.profileKey)
        }
    }
}
#endif

extension DictationE2ETests {
    func testDelayedRepeatEchoPreservesFollowingCorrectionProvenance() throws {
        let original = "😀 baad alpha baad gamma"
        var map = DictionaryCorrectionTextMap(originalText: original)
        XCTAssertTrue(map.replace(range: (original as NSString).range(of: "baad"), replacement: "Good"))
        let beforeEcho = map.text
        let repeated = try XCTUnwrap(DictionaryCorrectionReplacementPlan(sourceText: beforeEcho,
            range: (beforeEcho as NSString).range(of: "baad"), replacement: "Good"))
        let edited = repeated.text.replacingOccurrences(of: "alpha", with: "better")
        for range in repeated.ranges.reversed() { XCTAssertTrue(map.replace(range: range, replacement: repeated.replacement)) }
        let next = try XCTUnwrap(AutomaticDictionaryCorrectionDetector.candidate(before: map.text, after: edited,
            insertedRange: NSRange(location: 0, length: map.text.utf16.count)))
        XCTAssertEqual(next.correctedText, "better")
        XCTAssertEqual(map.originalRange(for: try XCTUnwrap(next.sourceUTF16Range)), (original as NSString).range(of: "alpha"))
        XCTAssertTrue(map.replace(range: try XCTUnwrap(next.sourceUTF16Range), replacement: next.correctedText))
        XCTAssertEqual(map.originalRange(for: (map.text as NSString).range(of: "gamma")), (original as NSString).range(of: "gamma"))
    }

    func testCorrectionOverlayShowsAllCorrectionsAndDismissesOnlyChosenRow() {
        let controller = DictionaryCorrectionOverlayController()
        defer { controller.concealPrivatePresentation() }
        let first = AutomaticDictionaryCorrectionCandidate(heardText: "Alhpa", correctedText: "Alpha")
        let second = AutomaticDictionaryCorrectionCandidate(heardText: "Btea", correctedText: "Beta")
        let third = AutomaticDictionaryCorrectionCandidate(heardText: "Gmma", correctedText: "Gamma")
        controller.show(candidate: first) { _ in }
        controller.show(candidate: second) { _ in }
        controller.show(candidate: third) { _ in }
        XCTAssertEqual(controller.presentedCandidateIDs, [first.id, second.id, third.id])
        let deadline = controller.displayDeadline, generation = controller.progressGeneration
        controller.dismiss(id: second.id)
        XCTAssertEqual(controller.presentedCandidateIDs, [first.id, third.id])
        XCTAssertEqual(controller.displayDeadline, deadline)
        XCTAssertEqual(controller.progressGeneration, generation)
        controller.dismiss()
        XCTAssertTrue(controller.presentedCandidateIDs.isEmpty)
    }

    func testCorrectionOverlayReplacesIntermediateSpellingInPlace() {
        let controller = DictionaryCorrectionOverlayController()
        defer { controller.concealPrivatePresentation() }
        let first = AutomaticDictionaryCorrectionCandidate(heardText: "Alhpa", correctedText: "Alpha")
        var intermediate = AutomaticDictionaryCorrectionCandidate(heardText: "Btea", correctedText: "Beto")
        intermediate.observationID = "synthetic-recording:12:4"
        var final = AutomaticDictionaryCorrectionCandidate(heardText: "Btea", correctedText: "Beta")
        final.observationID = intermediate.observationID
        controller.show(candidate: first) { _ in }
        controller.show(candidate: intermediate) { _ in }
        controller.show(candidate: final) { _ in }
        XCTAssertEqual(controller.presentedCandidateIDs, [first.id, final.id])
        controller.withdrawSuggestion(final.id)
        XCTAssertEqual(controller.presentedCandidateIDs, [first.id])
    }

    func testGroupedCorrectionCountdownRestartsOnlyOnNewWord() {
        var now = ContinuousClock.now
        let initial = now
        let controller = DictionaryCorrectionOverlayController(now: { now })
        defer { controller.concealPrivatePresentation() }
        let first = AutomaticDictionaryCorrectionCandidate(heardText: "Alhpa", correctedText: "Alpha")
        let second = AutomaticDictionaryCorrectionCandidate(heardText: "Btea", correctedText: "Beta")
        controller.show(candidate: first) { _ in }
        XCTAssertEqual(controller.displayDeadline, initial.advanced(by: .seconds(10)))
        now = now.advanced(by: .seconds(8))
        controller.expireIfDue()
        XCTAssertEqual(controller.presentedCandidateIDs, [first.id])
        controller.show(candidate: second) { _ in }
        let deadline = initial.advanced(by: .seconds(18)), generation = controller.progressGeneration
        XCTAssertEqual(controller.displayDeadline, deadline)
        controller.dismiss(id: first.id)
        XCTAssertEqual(controller.displayDeadline, deadline)
        XCTAssertEqual(controller.progressGeneration, generation)
        now = initial.advanced(by: .seconds(11))
        controller.expireIfDue()
        XCTAssertEqual(controller.presentedCandidateIDs, [second.id])
        now = deadline
        controller.expireIfDue()
        XCTAssertTrue(controller.presentedCandidateIDs.isEmpty)
    }

    func testIdempotentAudioCorrectionStillAcknowledgesWithoutUndoingEarlierSample() async throws {
        let controller = DictionaryCorrectionOverlayController()
        defer { controller.concealPrivatePresentation() }
        let settings = SettingsStore.shared
        let oldEntries = settings.customDictionaryEntries
        let oldEnabled = settings.automaticDictionaryLearningEnabled
        defer { settings.customDictionaryEntries = oldEntries; settings.automaticDictionaryLearningEnabled = oldEnabled }
        settings.automaticDictionaryLearningEnabled = true
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PronunciationDictionaryStore(fileURL: directory.appendingPathComponent("profiles.json"))
        let worker = DictionaryAudioLearningService(store: store,
            extract: { evidence in PronunciationEnrollmentCapture(values: [1, 0], sourceFrameCount: 1, modelKey: evidence.modelKey) },
            canProcess: { true })
        let evidence = DictionaryLearningAudioEvidence(recordingID: UUID(), modelKey: "parakeet-v3", observedText: "qeue",
            sourceWordRange: 0..<1, sourceSampleRange: 0..<1, focalSampleRange: 0..<1, samples: [0])
        let acknowledged = expectation(description: "Both distinct correction events acknowledged")
        acknowledged.expectedFulfillmentCount = 2
        let repeatedNoticeShown = expectation(description: "Second worker completion reaches the popup")
        controller.onPresentation = { session in
            if session.savedCorrection?.wasAlreadyPresent == true {
                XCTAssertEqual(session.successTitle, "Already in Dictionary")
                repeatedNoticeShown.fulfill()
            }
        }
        var receipts: [DictionaryAudioLearningService.SavedCorrection] = []
        for _ in 0..<2 {
            XCTAssertTrue(worker.learnCorrection(candidate: .init(heardText: "qeue", correctedText: "QueueE2EЁжик"),
                evidence: evidence, isValid: { true }, didSave: {
                    receipts.append($0); controller.showSavedCorrection($0); acknowledged.fulfill()
                }))
        }
        await fulfillment(of: [acknowledged], timeout: 5)
        await fulfillment(of: [repeatedNoticeShown], timeout: 2)
        XCTAssertEqual(controller.presentedSessions.count, 2)
        XCTAssertEqual(receipts.count, 2)
        if receipts.count == 2 {
            XCTAssertFalse(receipts[0].wasAlreadyPresent)
            XCTAssertTrue(receipts[1].wasAlreadyPresent)
            let duplicateRow = try XCTUnwrap(controller.presentedSessions.last)
            duplicateRow.undoSavedCorrection()
            XCTAssertTrue(duplicateRow.didUndoSavedCorrection)
            XCTAssertEqual(controller.presentedSessions.count, 1, "Undo of a duplicate closes only its confirmation")
            let undone = try await worker.undoSavedCorrection(receipts[1])
            XCTAssertFalse(undone, "A repeated acknowledgement cannot delete the earlier reference")
        }
        let profiles = await store.allProfiles()
        XCTAssertEqual(profiles.first?.enrollments.count, 1)
        await worker.prepareForPrivateProfileTransition()
    }
}

extension DictationE2ETests {
    func testGroupedUndoRemovesOnlyChosenSaveWithoutRestartingSharedProgress() async throws {
        let settings = SettingsStore.shared
        let previousEntries = settings.customDictionaryEntries, previousEnabled = settings.automaticDictionaryLearningEnabled
        defer { settings.customDictionaryEntries = previousEntries; settings.automaticDictionaryLearningEnabled = previousEnabled }
        settings.automaticDictionaryLearningEnabled = true
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PronunciationDictionaryStore(fileURL: directory.appendingPathComponent("profiles.json"))
        let worker = DictionaryAudioLearningService(store: store,
            extract: { evidence in PronunciationEnrollmentCapture(values: [1, 0], sourceFrameCount: 1, modelKey: evidence.modelKey) },
            canProcess: { true })
        let controller = DictionaryCorrectionOverlayController(audioLearning: worker)
        defer { controller.concealPrivatePresentation() }
        let recording = UUID(), saved = expectation(description: "Both saves visible in one panel")
        saved.expectedFulfillmentCount = 2
        for (index, word) in ["GroupedAlphaE2E", "GroupedBetaE2E"].enumerated() {
            let evidence = DictionaryLearningAudioEvidence(recordingID: recording, modelKey: "parakeet-v3", observedText: "mistyped",
                sourceWordRange: index..<(index + 1), sourceSampleRange: 0..<2, focalSampleRange: index..<(index + 1), samples: [0, 0])
            XCTAssertTrue(worker.learnCorrection(candidate: .init(heardText: "mistyped", correctedText: word), evidence: evidence,
                isValid: { true }, didSave: { controller.showSavedCorrection($0); saved.fulfill() }))
        }
        await fulfillment(of: [saved], timeout: 5)
        XCTAssertEqual(controller.presentedSessions.count, 2)
        let first = try XCTUnwrap(controller.presentedSessions.first)
        let second = try XCTUnwrap(controller.presentedSessions.last)
        let firstReceipt = try XCTUnwrap(first.savedCorrection), secondReceipt = try XCTUnwrap(second.savedCorrection)
        let deadline = controller.displayDeadline, generation = controller.progressGeneration
        let undone = expectation(description: "Chosen row Undo finished")
        let originalSuccess = first.onSuccess
        first.onSuccess = { originalSuccess?(); undone.fulfill() }
        first.undoSavedCorrection()
        await fulfillment(of: [undone], timeout: 2)
        XCTAssertTrue(first.didUndoSavedCorrection)
        XCTAssertFalse(second.didUndoSavedCorrection)
        XCTAssertEqual(controller.presentedCandidateIDs, [second.candidate.id])
        XCTAssertEqual(controller.displayDeadline, deadline)
        XCTAssertEqual(controller.progressGeneration, generation)
        let profiles = await store.allProfiles()
        XCTAssertFalse(profiles.contains { $0.dictionaryEntryID == firstReceipt.entry.id })
        XCTAssertTrue(profiles.contains { $0.dictionaryEntryID == secondReceipt.entry.id })
        await worker.prepareForPrivateProfileTransition()
    }
}

extension DictationE2ETests {
    func testGroupedCorrectionReplacesCompletedFallbackRowForSameSource() throws {
        let settings = SettingsStore.shared, previous = SettingsStore.shared.customDictionaryEntries
        defer { settings.customDictionaryEntries = previous }
        settings.customDictionaryEntries = []
        let controller = DictionaryCorrectionOverlayController()
        defer { controller.concealPrivatePresentation() }
        var intermediate = AutomaticDictionaryCorrectionCandidate(heardText: "Btea", correctedText: "Beto")
        intermediate.observationID = "synthetic-recording:12:4"
        var final = AutomaticDictionaryCorrectionCandidate(heardText: "Btea", correctedText: "Beta")
        final.observationID = intermediate.observationID
        controller.show(candidate: intermediate) { _ in }
        let row = try XCTUnwrap(controller.presentedSessions.first)
        row.addOnlyCorrection()
        XCTAssertEqual(row.screen, .success)
        XCTAssertTrue(controller.presentedCandidateIDs.isEmpty)
        controller.show(candidate: final) { _ in }
        XCTAssertEqual(controller.presentedCandidateIDs, [final.id])
        controller.withdrawSuggestion(final.id)
        XCTAssertTrue(controller.presentedCandidateIDs.isEmpty)
    }
}


extension DictationE2ETests {
    func testCorrectionPlacementProtectsWholeEditorAndPrefersAboveThenBelow() throws {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let size = CGSize(width: 500, height: 220)
        let bottomEditor = CGRect(x: 300, y: 40, width: 900, height: 380)
        let above = try XCTUnwrap(DictionaryCorrectionOverlayPlacement.frame(size: size, screen: screen, editor: bottomEditor))
        XCTAssertGreaterThanOrEqual(above.minY, bottomEditor.maxY + 10)
        XCTAssertFalse(above.intersects(bottomEditor))
        let topEditor = CGRect(x: 300, y: 500, width: 900, height: 380)
        let below = try XCTUnwrap(DictionaryCorrectionOverlayPlacement.frame(size: size, screen: screen, editor: topEditor))
        XCTAssertLessThanOrEqual(below.maxY, topEditor.minY - 10)
        XCTAssertFalse(below.intersects(topEditor))
    }

    func testCorrectionPlacementUsesSideOrScrollSpaceAndNeverCoversFullScreenEditor() throws {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let narrow = CGRect(x: 10, y: 10, width: 500, height: 880)
        let side = try XCTUnwrap(DictionaryCorrectionOverlayPlacement.frame(size: .init(width: 500, height: 300), screen: screen, editor: narrow))
        XCTAssertGreaterThanOrEqual(side.minX, narrow.maxX + 10)
        let wide = CGRect(x: 10, y: 10, width: 1420, height: 500)
        let region = try XCTUnwrap(DictionaryCorrectionOverlayPlacement.region(size: .init(width: 500, height: 600), screen: screen, editor: wide, minimumHeight: 180))
        XCTAssertLessThan(region.height, 600)
        XCTAssertFalse(region.intersects(wide))
        XCTAssertNil(DictionaryCorrectionOverlayPlacement.frame(size: .init(width: 500, height: 300), screen: screen, editor: screen))
        XCTAssertNil(DictionaryCorrectionOverlayPlacement.region(size: .init(width: 500, height: 300), screen: screen, editor: screen, minimumHeight: 180))
    }

    func testCorrectionPlacementPreservesSafeDragAndRepositionsAfterGrowth() throws {
        let screen = CGRect(x: -1440, y: -200, width: 1440, height: 900)
        let editor = CGRect(x: -1100, y: -100, width: 1000, height: 300)
        let anchor = CGPoint(x: -1200, y: 500)
        let first = try XCTUnwrap(DictionaryCorrectionOverlayPlacement.frame(size: .init(width: 500, height: 220), screen: screen, editor: editor, manualTopLeft: anchor))
        XCTAssertEqual(first.origin, CGPoint(x: -1200, y: 280))
        let grown = try XCTUnwrap(DictionaryCorrectionOverlayPlacement.frame(size: .init(width: 500, height: 400), screen: screen, editor: editor, manualTopLeft: anchor))
        XCTAssertFalse(grown.intersects(editor.insetBy(dx: -10, dy: -10)))
        XCTAssertTrue(screen.contains(grown))
        let transformed = DictionaryCorrectionOverlayPlacement.appKitFrame(accessibilityFrame: CGRect(x: -1200, y: 300, width: 800, height: 400), primaryScreenTop: 900)
        XCTAssertEqual(transformed, CGRect(x: -1200, y: 200, width: 800, height: 400))
    }

    func testConfirmSavedCorrectionKeepsAudioAndDismissesOnlyItsRow() async throws {
        let settings = SettingsStore.shared
        let previousEntries = settings.customDictionaryEntries, previousEnabled = settings.automaticDictionaryLearningEnabled
        defer { settings.customDictionaryEntries = previousEntries; settings.automaticDictionaryLearningEnabled = previousEnabled }
        settings.automaticDictionaryLearningEnabled = true
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PronunciationDictionaryStore(fileURL: directory.appendingPathComponent("profiles.json"))
        let worker = DictionaryAudioLearningService(store: store,
            extract: { evidence in PronunciationEnrollmentCapture(values: [1, 0], sourceFrameCount: 1, modelKey: evidence.modelKey) }, canProcess: { true })
        let controller = DictionaryCorrectionOverlayController(audioLearning: worker)
        defer { controller.concealPrivatePresentation() }
        let saved = expectation(description: "Both saved rows appear")
        saved.expectedFulfillmentCount = 2
        for (index, word) in ["ConfirmAlphaE2E", "ConfirmBetaE2E"].enumerated() {
            let evidence = DictionaryLearningAudioEvidence(recordingID: UUID(), modelKey: "parakeet-v3", observedText: "mistyped",
                sourceWordRange: index..<(index + 1), sourceSampleRange: 0..<2, focalSampleRange: index..<(index + 1), samples: [0, 0])
            XCTAssertTrue(worker.learnCorrection(candidate: .init(heardText: "mistyped", correctedText: word), evidence: evidence,
                isValid: { true }, didSave: { controller.showSavedCorrection($0); saved.fulfill() }))
        }
        await fulfillment(of: [saved], timeout: 5)
        let rows = controller.presentedSessions
        XCTAssertEqual(rows.count, 2)
        guard rows.count == 2 else { return }
        let deadline = controller.displayDeadline, generation = controller.progressGeneration
        let originalEntries = settings.customDictionaryEntries
        let originalProfiles = await store.allProfiles()
        controller.confirm(id: rows[0].candidate.id)
        XCTAssertEqual(controller.presentedCandidateIDs, [rows[1].candidate.id])
        XCTAssertEqual(controller.displayDeadline, deadline)
        XCTAssertEqual(controller.progressGeneration, generation)
        XCTAssertFalse(rows[0].didUndoSavedCorrection)
        controller.confirm(id: rows[1].candidate.id)
        XCTAssertTrue(controller.presentedCandidateIDs.isEmpty)
        XCTAssertFalse(controller.isPresented)
        XCTAssertEqual(settings.customDictionaryEntries, originalEntries)
        let profiles = await store.allProfiles()
        XCTAssertEqual(profiles.map(\.id), originalProfiles.map(\.id))
        await worker.prepareForPrivateProfileTransition()
    }

    func testConfirmCannotSilentlyAcceptUnsavedProposal() {
        let controller = DictionaryCorrectionOverlayController()
        defer { controller.concealPrivatePresentation() }
        let proposal = AutomaticDictionaryCorrectionCandidate(heardText: "whte label", correctedText: "White Label")
        controller.show(candidate: proposal) { _ in XCTFail("Unsaved proposal must not be accepted") }
        controller.confirm(id: proposal.id)
        XCTAssertEqual(controller.presentedCandidateIDs, [proposal.id])
    }
}


extension DictationE2ETests {
    func testRepeatedPhraseUsesWholeValueWhenEditorCannotWriteSelectedText() throws {
        let prefix = "Earlier untouched field text. "
        let dictated = "White Label supports billing. White Label supports themes. White Label supports API."
        let before = prefix + dictated
        let edited = prefix + dictated.replacingOccurrences(of: "White Label supports billing", with: "Whitelabel supports billing")
        let scope = NSRange(location: prefix.utf16.count, length: dictated.utf16.count)
        let candidate = try XCTUnwrap(AutomaticDictionaryCorrectionDetector.candidate(before: before, after: edited, insertedRange: scope, allowsInsertionAtEnd: true))
        XCTAssertEqual(candidate.heardText, "White Label")
        XCTAssertEqual(candidate.correctedText, "Whitelabel")
        let currentScope = NSRange(location: scope.location, length: edited.utf16.count - scope.location)
        let match = try XCTUnwrap(DictionaryCorrectionReplacementPlan.exactTermRanges(of: candidate.heardText, in: edited, scope: currentScope).first)
        let plan = try XCTUnwrap(DictionaryCorrectionReplacementPlan(sourceText: edited, range: match, replacement: candidate.correctedText, scope: currentScope))
        var editorValue = edited
        let selection = NSRange(location: edited.utf16.count, length: 0)
        XCTAssertEqual(plan.writeOnce(scope: currentScope,
            before: selection,
            after: try XCTUnwrap(plan.mappedRange(selection)),
            access: (canSelect: false, canSetValue: true),
            read: { .init(value: editorValue, selection: selection) },
            select: { _ in true },
            send: { text, isSelected in XCTAssertFalse(isSelected); editorValue = text; return true }), .sent)
        XCTAssertEqual(editorValue, prefix + dictated.replacingOccurrences(of: "White Label", with: "Whitelabel"))
        XCTAssertFalse(editorValue.contains("White Label"))
    }

    func testARepeatIsWrittenOnceAndNeverOverNewInput() throws {
        let text = "Good, baad.", caret = NSRange(location: 4, length: 0), scope = NSRange(location: 0, length: text.utf16.count)
        let plan = try XCTUnwrap(DictionaryCorrectionReplacementPlan(sourceText: text, range: (text as NSString).range(of: "baad"), replacement: "Good"))
        var value = text, selection = caret, writes: [Bool] = [], typesDuringSelection = false
        func write(select: Bool, set: Bool, answer: Bool = true) -> DictionaryCorrectionWrite {
            plan.writeOnce(scope: scope, before: caret, after: caret, access: (select, set), read: {
                .init(value: value, selection: selection)
            }, select: { range in
                selection = range
                if typesDuringSelection { value += " New" }
                return true
            }, send: { _, isSelected in writes.append(isSelected); return answer })
        }
        typesDuringSelection = true
        XCTAssertEqual(write(select: true, set: true), .unsent)
        XCTAssertEqual(writes, [])
        typesDuringSelection = false
        value = text
        selection = caret
        // A refused or unconfirmed selected write is never followed by a second, whole one.
        XCTAssertEqual(write(select: true, set: true, answer: false), .refused)
        XCTAssertEqual(writes, [true])
        XCTAssertEqual(selection, caret)
        XCTAssertEqual(write(select: false, set: true), .sent)
        XCTAssertEqual(writes, [true, false])
        value += " New"
        XCTAssertEqual(write(select: true, set: true), .unsent)
        XCTAssertEqual(write(select: false, set: false), .refused)
        XCTAssertEqual(writes, [true, false])
    }

    func testWhiteLabelHistoryPlanReplacesExactOccurrencesAndPreservesOtherSpellings() throws {
        let text = "White Label, White Label. White Labeling and White Labele stay distinct."
        let plan = try XCTUnwrap(DictionaryCorrectionReplacementPlan(sourceText: text,
            range: (text as NSString).range(of: "White Label"), replacement: "Whitelabel"))
        XCTAssertEqual(plan.text, "Whitelabel, Whitelabel. White Labeling and White Labele stay distinct.")
    }
}

extension DictationE2ETests {
    func testAutomaticWordOnlySaveShowsReceiptAndDoneKeepsWord() async throws {
        let settings = SettingsStore.shared, previous = SettingsStore.shared.customDictionaryEntries
        let enabled = settings.automaticDictionaryLearningEnabled
        defer { settings.customDictionaryEntries = previous; settings.automaticDictionaryLearningEnabled = enabled }
        settings.customDictionaryEntries = []; settings.automaticDictionaryLearningEnabled = true
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PronunciationDictionaryStore(fileURL: directory.appendingPathComponent("profiles.json"))
        let worker = DictionaryAudioLearningService(store: store, canProcess: { false })
        let candidate = AutomaticDictionaryCorrectionCandidate(heardText: "AutpWord", correctedText: "AutoWordOnlyE2E")
        let receipt = try XCTUnwrap(worker.saveCorrectionWithoutAudio(candidate: candidate, evidenceID: candidate.id, isValid: { true }))
        XCTAssertFalse(receipt.audioWasSaved)
        XCTAssertTrue(receipt.createdEntry)
        XCTAssertTrue(receipt.entry.triggers.isEmpty, "Missing audio must not authorize a permanent text rule")
        XCTAssertTrue(settings.customDictionaryEntries.contains(receipt.entry))
        let controller = DictionaryCorrectionOverlayController(audioLearning: worker)
        defer { controller.concealPrivatePresentation() }
        controller.showSavedCorrection(receipt)
        let row = try XCTUnwrap(controller.presentedSessions.first)
        XCTAssertEqual(row.screen, .success)
        XCTAssertFalse(try XCTUnwrap(row.savedCorrection).audioWasSaved)
        controller.confirm(id: row.candidate.id)
        XCTAssertTrue(controller.presentedCandidateIDs.isEmpty)
        XCTAssertTrue(settings.customDictionaryEntries.contains(receipt.entry))
        let profiles = await store.allProfiles()
        XCTAssertTrue(profiles.isEmpty)
        await worker.prepareForPrivateProfileTransition()
    }

    func testAutomaticWordOnlyUndoPreservesOtherEventsExistingWordsAndManualEdits() async throws {
        let settings = SettingsStore.shared, previous = SettingsStore.shared.customDictionaryEntries
        let enabled = settings.automaticDictionaryLearningEnabled
        defer { settings.customDictionaryEntries = previous; settings.automaticDictionaryLearningEnabled = enabled }
        settings.customDictionaryEntries = []; settings.automaticDictionaryLearningEnabled = true
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PronunciationDictionaryStore(fileURL: directory.appendingPathComponent("profiles.json"))
        let worker = DictionaryAudioLearningService(store: store, canProcess: { false })
        let candidate = AutomaticDictionaryCorrectionCandidate(heardText: "Wrod", correctedText: "WordOnlyUndoE2E")
        let first = try XCTUnwrap(worker.saveCorrectionWithoutAudio(candidate: candidate, evidenceID: UUID(), isValid: { true }))
        let second = try XCTUnwrap(worker.saveCorrectionWithoutAudio(candidate: candidate, evidenceID: UUID(), isValid: { true }))
        let firstUndone = try await worker.undoSavedCorrection(first)
        XCTAssertTrue(firstUndone)
        XCTAssertTrue(settings.customDictionaryEntries.contains(first.entry), "Another event still depends on this word")
        let secondUndone = try await worker.undoSavedCorrection(second)
        XCTAssertTrue(secondUndone)
        XCTAssertFalse(settings.customDictionaryEntries.contains(first.entry))
        let existing = SettingsStore.CustomDictionaryEntry(triggers: ["explicit spelling"], replacement: "ExistingWordE2E")
        settings.customDictionaryEntries = [existing]
        let existingReceipt = try XCTUnwrap(worker.saveCorrectionWithoutAudio(candidate: .init(heardText: "Exsting", correctedText: existing.replacement), evidenceID: UUID(), isValid: { true }))
        XCTAssertFalse(existingReceipt.createdEntry)
        _ = try await worker.undoSavedCorrection(existingReceipt)
        XCTAssertEqual(settings.customDictionaryEntries, [existing])
        let editedReceipt = try XCTUnwrap(worker.saveCorrectionWithoutAudio(candidate: candidate, evidenceID: UUID(), isValid: { true }))
        let edited = SettingsStore.CustomDictionaryEntry(id: editedReceipt.entry.id, triggers: ["later manual change"], replacement: editedReceipt.entry.replacement)
        settings.customDictionaryEntries = [existing, edited]
        _ = try await worker.undoSavedCorrection(editedReceipt)
        XCTAssertEqual(settings.customDictionaryEntries, [existing, edited])
        XCTAssertNil(worker.saveCorrectionWithoutAudio(candidate: candidate, evidenceID: UUID(), isValid: { false }))
        await worker.prepareForPrivateProfileTransition()
    }

    func testAudioPreparationFailureAutomaticallySavesWordAndSupportsPopupUndo() async throws {
        let settings = SettingsStore.shared, previous = SettingsStore.shared.customDictionaryEntries
        let enabled = settings.automaticDictionaryLearningEnabled
        defer { settings.customDictionaryEntries = previous; settings.automaticDictionaryLearningEnabled = enabled }
        settings.customDictionaryEntries = []; settings.automaticDictionaryLearningEnabled = true
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PronunciationDictionaryStore(fileURL: directory.appendingPathComponent("profiles.json"))
        let worker = DictionaryAudioLearningService(store: store, extract: { _ in throw PronunciationDictionaryStoreError.inconsistentEnrollment }, canProcess: { true })
        let controller = DictionaryCorrectionOverlayController(audioLearning: worker)
        defer { controller.concealPrivatePresentation() }
        let candidate = AutomaticDictionaryCorrectionCandidate(heardText: "AutpFailure", correctedText: "AutoFailureE2E")
        let evidence = DictionaryLearningAudioEvidence(recordingID: UUID(), modelKey: "parakeet-v3", observedText: candidate.heardText,
            sourceWordRange: 0..<1, sourceSampleRange: 0..<2, focalSampleRange: 0..<1, samples: [0, 0])
        let published = expectation(description: "Failure produces an automatic word-only receipt")
        XCTAssertTrue(worker.learnCorrection(candidate: candidate, evidence: evidence, evidenceID: candidate.id, isValid: { true }, didSave: { _ in
            XCTFail("Failed extraction cannot claim persisted audio")
        }, didFail: {
            if let receipt = worker.saveCorrectionWithoutAudio(candidate: candidate, evidenceID: candidate.id, isValid: { true }) {
                controller.showSavedCorrection(receipt); published.fulfill()
            }
        }))
        await fulfillment(of: [published], timeout: 3)
        let row = try XCTUnwrap(controller.presentedSessions.first)
        let receipt = try XCTUnwrap(row.savedCorrection)
        XCTAssertFalse(receipt.audioWasSaved)
        let undone = expectation(description: "Actual row Undo removes the automatic word-only event")
        let completion = row.onSuccess
        row.onSuccess = { completion?(); undone.fulfill() }
        row.undoSavedCorrection()
        await fulfillment(of: [undone], timeout: 3)
        XCTAssertTrue(controller.presentedCandidateIDs.isEmpty)
        XCTAssertFalse(settings.customDictionaryEntries.contains(receipt.entry))
        let profiles = await store.allProfiles()
        XCTAssertTrue(profiles.isEmpty)
        let expired = DictionaryAudioLearningService(store: store, lifetime: 0, canProcess: { false })
        let expiredCandidate = AutomaticDictionaryCorrectionCandidate(heardText: "Expried", correctedText: "ExpiredAutomaticE2E")
        var expiredReceipt: DictionaryAudioLearningService.SavedCorrection?
        XCTAssertTrue(expired.learnCorrection(candidate: expiredCandidate, evidence: evidence, isValid: { true }, didFail: {
            expiredReceipt = expired.saveCorrectionWithoutAudio(candidate: expiredCandidate, evidenceID: expiredCandidate.id, isValid: { true })
        }))
        XCTAssertFalse(try XCTUnwrap(expiredReceipt).audioWasSaved)
        XCTAssertTrue(settings.customDictionaryEntries.contains { $0.replacement == expiredCandidate.correctedText })
        await expired.prepareForPrivateProfileTransition()
        await worker.prepareForPrivateProfileTransition()
    }

    func testAudioSuccessAutomaticallySavesBothWithoutFailureFallback() async throws {
        let settings = SettingsStore.shared, previous = SettingsStore.shared.customDictionaryEntries
        let enabled = settings.automaticDictionaryLearningEnabled
        defer { settings.customDictionaryEntries = previous; settings.automaticDictionaryLearningEnabled = enabled }
        settings.customDictionaryEntries = []; settings.automaticDictionaryLearningEnabled = true
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PronunciationDictionaryStore(fileURL: directory.appendingPathComponent("profiles.json"))
        let worker = DictionaryAudioLearningService(store: store,
            extract: { evidence in .init(values: [1, 0], sourceFrameCount: 1, modelKey: evidence.modelKey) }, canProcess: { true })
        let candidate = AutomaticDictionaryCorrectionCandidate(heardText: "AutpAudio", correctedText: "AutoAudioE2E")
        let evidence = DictionaryLearningAudioEvidence(recordingID: UUID(), modelKey: "parakeet-v3", observedText: candidate.heardText,
            sourceWordRange: 0..<1, sourceSampleRange: 0..<2, focalSampleRange: 0..<1, samples: [0, 0])
        let saved = expectation(description: "Word and original audio committed automatically")
        var receipt: DictionaryAudioLearningService.SavedCorrection?
        XCTAssertTrue(worker.learnCorrection(candidate: candidate, evidence: evidence, isValid: { true }, didSave: {
            receipt = $0; saved.fulfill()
        }, didFail: { XCTFail("A successful audio save must not fall back") }))
        await fulfillment(of: [saved], timeout: 3)
        let committed = try XCTUnwrap(receipt)
        XCTAssertTrue(committed.audioWasSaved)
        XCTAssertTrue(settings.customDictionaryEntries.contains(committed.entry))
        let storedProfiles = await store.allProfiles()
        let profile = try XCTUnwrap(storedProfiles.first)
        let capture = try XCTUnwrap(profile.enrollments.first)
        let clip = try await store.originalAudioSamples(for: capture, entryID: committed.entry.id)
        XCTAssertEqual(clip, [0])
        await worker.prepareForPrivateProfileTransition()
    }

    func testRevokedAutomaticCorrectionCannotFallBackAfterDelayedPreparation() async throws {
        let settings = SettingsStore.shared, previous = SettingsStore.shared.customDictionaryEntries
        let enabled = settings.automaticDictionaryLearningEnabled
        defer { settings.customDictionaryEntries = previous; settings.automaticDictionaryLearningEnabled = enabled }
        settings.customDictionaryEntries = []; settings.automaticDictionaryLearningEnabled = true
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PronunciationDictionaryStore(fileURL: directory.appendingPathComponent("profiles.json"))
        let worker = DictionaryAudioLearningService(store: store,
            extract: { evidence in .init(values: [1, 0], sourceFrameCount: 1, modelKey: evidence.modelKey) }, canProcess: { true })
        let evidence = DictionaryLearningAudioEvidence(recordingID: UUID(), modelKey: "parakeet-v3", observedText: "OldTypo",
            sourceWordRange: 0..<1, sourceSampleRange: 0..<2, focalSampleRange: 0..<1, samples: [0, 0])
        var valid = true
        var release: CheckedContinuation<Void, Never>?
        let started = expectation(description: "Preparing old edit"), returned = expectation(description: "Old preparation retired")
        XCTAssertTrue(worker.learnCorrection(candidate: .init(heardText: "OldTypo", correctedText: "OldCorrectionE2E"), evidence: evidence,
            isValid: { valid }, didSave: { _ in XCTFail("Stale edit saved") }, didFail: { XCTFail("Stale edit fell back") }, beforePreparation: {
                await withCheckedContinuation { release = $0; started.fulfill() }
                returned.fulfill()
            }))
        await fulfillment(of: [started], timeout: 3)
        valid = false; release?.resume()
        await fulfillment(of: [returned], timeout: 3)
        await worker.pauseForForegroundAdmission()
        XCTAssertTrue(settings.customDictionaryEntries.isEmpty)
        let profiles = await store.allProfiles()
        XCTAssertTrue(profiles.isEmpty)
        worker.resumeAfterForegroundAdmission()
        await worker.prepareForPrivateProfileTransition()
    }
}


extension DictationE2ETests {
    func testFreshWordOnlyEventKeepsUndoOwnershipAfterOriginalEventExpires() async throws {
        let settings = SettingsStore.shared, previous = SettingsStore.shared.customDictionaryEntries
        let enabled = settings.automaticDictionaryLearningEnabled
        defer { settings.customDictionaryEntries = previous; settings.automaticDictionaryLearningEnabled = enabled }
        settings.customDictionaryEntries = []; settings.automaticDictionaryLearningEnabled = true
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PronunciationDictionaryStore(fileURL: directory.appendingPathComponent("profiles.json"))
        var now = Date(timeIntervalSince1970: 1_000)
        let worker = DictionaryAudioLearningService(store: store, ownershipNow: { now }, canProcess: { false })
        let candidate = AutomaticDictionaryCorrectionCandidate(heardText: "Ownrship", correctedText: "OwnershipRenewalE2E")
        _ = try XCTUnwrap(worker.saveCorrectionWithoutAudio(candidate: candidate, evidenceID: UUID(), isValid: { true }))
        now.addTimeInterval(599)
        let fresh = try XCTUnwrap(worker.saveCorrectionWithoutAudio(candidate: candidate, evidenceID: UUID(), isValid: { true }))
        XCTAssertTrue(fresh.createdEntry)
        now.addTimeInterval(2)
        let other = try XCTUnwrap(worker.saveCorrectionWithoutAudio(candidate: .init(heardText: "Othr", correctedText: "OtherOwnershipE2E"),
            evidenceID: UUID(), isValid: { true }))
        let undone = try await worker.undoSavedCorrection(fresh)
        XCTAssertTrue(undone)
        XCTAssertFalse(settings.customDictionaryEntries.contains(fresh.entry), "The currently visible event retains Undo ownership")
        XCTAssertTrue(settings.customDictionaryEntries.contains(other.entry))
        await worker.prepareForPrivateProfileTransition()
    }
}
