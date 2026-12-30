@testable import FluidVoice_Debug
import Foundation
import XCTest

final class HistoryDictionaryRecordingIdentityTests: XCTestCase {
    /// Learned pronunciations keep this ID as their recording. A different digest would orphan them.
    func testARecordingKeepsItsIdentityBetweenReleases() throws {
        let entry = try XCTUnwrap(UUID(uuidString: "6F9619FF-8B86-4011-B42D-00C04FC964FF"))
        XCTAssertEqual(HistoryDictionaryAudioLearningService.recordingID(entryID: entry, fileName: "dictation-1.wav").uuidString,
                       "139FD832-BC2A-8508-9AAB-BD7F783D100B")
    }
}

#if DEBUG
extension PichiDictionaryCorrectionFlowTests {
    func testFieldCorrectionAndHistoryReplayCountOnceBeforeAudioAttachment() async throws {
        try await self.checkRecordingIdentity(.pending)
    }

    func testFieldCorrectionAndHistoryReplayCountOnceAfterAudioSaveRetry() async throws {
        try await self.checkRecordingIdentity(.retry)
    }

    func testFieldCorrectionWithoutHistoryAudioKeepsItsRecordingID() async throws {
        try await self.checkRecordingIdentity(.disabled)
    }

    func testOnlyOneWorkerCanOwnTheReservedWAVAndAnotherWriteCannotReplaceIt() async throws {
        let defaults = try XCTUnwrap(CorrectionMemoryDefaults(suiteName: nil))
        let writer = TranscriptionHistoryWriter(defaults: defaults, url: self.directory.appendingPathComponent("history.sqlite3"))
        let audio = DictationAudioHistoryStore(rootDirectory: self.directory)
        let time = Date(), entryID = UUID()
        let original = try writer.admitRecordingWrite(entryID: entryID, saveGeneration: 0)
        let first = try audio.admitSave(for: original, timestamp: time)
        XCTAssertThrowsError(try audio.admitSave(for: original, timestamp: time)) { XCTAssertTrue($0 is CancellationError) }
        first.complete()
        let retry = try audio.admitSave(for: original, timestamp: time)
        first.complete()
        XCTAssertEqual(retry.fileName, first.fileName)
        XCTAssertThrowsError(try audio.admitSave(for: original, timestamp: time))
        let pcm = DictationAudioSnapshot(samples: [0.125, -0.25], sampleRate: 16_000, channels: 1)
        let metadata = try retry.save(snapshot: pcm, model: "synthetic")
        // A filename-only completion has no ownership of the new attempt.
        audio.completePendingSave(fileName: first.fileName)
        XCTAssertTrue(audio.audioFileExists(fileName: retry.fileName))
        XCTAssertTrue(audio.claimMetadata(metadata, from: retry, history: original))
        retry.complete()
        try await writer.finish(original)
        let later = try writer.admitRecordingWrite(entryID: entryID, saveGeneration: 0)
        let replacement = try audio.admitSave(for: later, timestamp: time)
        XCTAssertNotEqual(replacement.fileName, first.fileName)
        replacement.complete()
        try await writer.finish(later)
    }

    func testAudioReservationChangesOnlyTheIdentityOfTheLearningRecording() async throws {
        let history = try await self.makeHistory(in: self.directory)
        let output = try PrivateDictationCaptureOutput(id: UUID(), savesHistory: true, savesAudio: true, transcriptionModel: "test", history: history)
        let time = Date(timeIntervalSince1970: 500)
        let pcm = DictationAudioSnapshot(samples: Array(repeating: -0.125, count: 16_000), sampleRate: 16_000, channels: 1)
        let frames = DictionaryLearningFeatureFrames(extractorVersion: "test", frames: .init(offset: 0, frameDuration: 0.04, hiddenSize: 2, values: [1, 0]))
        let alignment = DictionaryLearningAlignment(modelKey: "test", words: [.init(text: "word", start: 0.1, end: 0.7)], featureFrames: [frames])
        let recording = try XCTUnwrap(DictionaryLearningRecording(alignment: alignment, samples: pcm.samples, now: time))
        let negativeOnly = try XCTUnwrap(DictionaryLearningRecording(alignment: alignment, samples: pcm.samples, retainAudio: false, now: time))
        output.saveAudio(nil, timestamp: time, model: "test")
        XCTAssertEqual(output.learningRecordingForDelivery(recording)?.id, recording.id)
        output.preserveLocalResult(text: "word", audio: pcm, timestamp: time)
        let bound = output.learningRecordingForDelivery(recording)
        let stripped = output.learningRecordingForDelivery(negativeOnly)
        XCTAssertNil(output.learningRecordingForDelivery(nil))
        let saved = await output.finish()
        XCTAssertTrue(saved)
        let linked = try XCTUnwrap(bound)
        XCTAssertNotEqual(linked.id, recording.id)
        XCTAssertEqual(linked.expiresAt, recording.expiresAt)
        XCTAssertEqual(linked.samples, pcm.samples)
        XCTAssertEqual(linked.alignment.words.map(\.text), ["word"])
        XCTAssertEqual(linked.alignment.words.first?.start, 0.1)
        XCTAssertEqual(linked.alignment.words.first?.end, 0.7)
        XCTAssertEqual(linked.alignment.featureFrames, [frames])
        XCTAssertEqual(stripped?.samples, [])
        XCTAssertEqual(stripped?.alignment.featureFrames, [])
        XCTAssertEqual(stripped?.expiresAt, negativeOnly.expiresAt)
    }

    func testEqualAudioFromSeparateDictationsStaysDistinctAndCannotFollowAProfileSwitch() async throws {
        let history = try await self.makeHistory(in: self.directory)
        let time = Date()
        let pcm = DictationAudioSnapshot(samples: Array(repeating: 0.125, count: 16_000), sampleRate: 16_000, channels: 1)
        let words = DictionaryLearningAlignment(modelKey: "test", words: [.init(text: "word", start: 0.1, end: 0.7)])
        let first = try XCTUnwrap(DictionaryLearningRecording(alignment: words, samples: pcm.samples))
        let second = try XCTUnwrap(DictionaryLearningRecording(alignment: words, samples: pcm.samples))
        let a = try PrivateDictationCaptureOutput(id: UUID(), savesHistory: true, savesAudio: true, transcriptionModel: "test", history: history)
        let b = try PrivateDictationCaptureOutput(id: UUID(), savesHistory: true, savesAudio: true, transcriptionModel: "test", history: history)
        a.preserveLocalResult(text: "word", audio: pcm, timestamp: time)
        b.preserveLocalResult(text: "word", audio: pcm, timestamp: time)
        let secondID = b.learningRecordingForDelivery(second)?.id
        let firstID = a.learningRecordingForDelivery(first)?.id
        let savedB = await b.finish()
        let savedA = await a.finish()
        XCTAssertTrue(savedA && savedB)
        XCTAssertNotEqual(firstID, secondID)
        for (output, boundID) in [(a, firstID), (b, secondID)] {
            let entry = try XCTUnwrap(history.entries.first { $0.id == output.admission?.entryID })
            let audio = try XCTUnwrap(entry.audio)
            XCTAssertEqual(boundID, HistoryDictionaryAudioLearningService.recordingID(entryID: entry.id, fileName: audio.fileName))
        }
        let previous = PrivateProfileStorage.current
        PrivateProfileStorage.select(try PrivateProfileStorage.proposed(context: nil, generation: UUID(), legacyRootDirectory: self.directory))
        defer { PrivateProfileStorage.select(previous) }
        XCTAssertNil(a.learningRecordingForDelivery(first))
        XCTAssertNil(b.learningRecordingForDelivery(second))
    }

    private enum AudioSave { case pending, retry, disabled }

    private func checkRecordingIdentity(_ save: AudioSave) async throws {
        let history = try await self.makeHistory(in: self.directory)
        let audioFolder = self.directory.appendingPathComponent("DictationAudioHistory")
        if save == .retry {
            try FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
            try Data("blocked".utf8).write(to: audioFolder)
        }
        let store = PronunciationDictionaryStore(fileURL: self.directory.appendingPathComponent("samples.json"))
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

        let heard = "пиччи", model = "synthetic"
        let pcm = DictationAudioSnapshot(samples: Array(repeating: 0.25, count: 16_000), sampleRate: 16_000, channels: 1)
        let recording = try XCTUnwrap(DictionaryLearningRecording(
            alignment: .init(modelKey: model, words: [.init(text: heard, start: 0.2, end: 0.8)]), samples: pcm.samples))
        let output = try PrivateDictationCaptureOutput(id: UUID(),
            savesHistory: true,
            savesAudio: save != .disabled,
            transcriptionModel: model,
            history: history)
        let admission = try XCTUnwrap(output.admission)
        let time = Date()
        history.addEntry(timestamp: time, rawText: heard, processedText: heard, appName: "", windowTitle: "", admission: admission)
        output.saveAudio(pcm, timestamp: time, model: model)

        // Start tracking in the same main-actor turn. The WAV cannot have attached yet.
        XCTAssertNil(history.entries.first?.audio)
        let row = try XCTUnwrap(DictationHistoryCorrectionSession(history: history, entryID: admission.entryID, deliveredText: heard, profile: output.profile))
        self.field.value = heard
        self.field.selection = NSRange(location: heard.utf16.count, length: 0)
        tracker.beginObservingInsertion(heard, targetPID: nil, learningRecording: output.learningRecordingForDelivery(recording), historyCorrection: row)
        self.field.value = "Pichi"
        self.field.selection = NSRange(location: self.field.value.utf16.count, length: 0)
        tracker.observe(self.field.snapshot())
        self.clock.advance(.seconds(3))
        await tracker.settleCorrections()

        let first = await output.finish()
        XCTAssertEqual(first, save != .retry)
        if save == .retry {
            try FileManager.default.removeItem(at: audioFolder)
            let retried = await output.finish()
            XCTAssertTrue(retried)
        }
        let limit = ContinuousClock.now.advanced(by: .seconds(5))
        while worker.pendingCount > 0, ContinuousClock.now < limit { await Task.yield() }
        XCTAssertEqual(worker.pendingCount, 0)
        let profiles = await store.allProfiles()
        let early = try XCTUnwrap(profiles.first?.enrollments.first)
        let entry = try XCTUnwrap(history.entries.first { $0.id == admission.entryID })
        XCTAssertEqual(entry.processedText, "Pichi")
        if save == .disabled {
            XCTAssertNil(entry.audio)
            XCTAssertEqual(early.sourceRecordingID, recording.id)
            return
        }
        let audio = try XCTUnwrap(entry.audio)
        let replayID = HistoryDictionaryAudioLearningService.recordingID(entryID: entry.id, fileName: audio.fileName)
        XCTAssertEqual(early.sourceRecordingID, replayID)
        // A new approval and a slightly different alignment still describe the same utterance.
        var replay = early
        replay.originalAudioID = UUID()
        replay.sourceRecordingID = replayID
        replay.sourceFocalRange = 3_100..<12_900
        let votes = [early, replay]
        XCTAssertEqual(PronunciationDictionaryStore.matchingEnrollments(votes), [replay])
        XCTAssertEqual(GigaAMEncoderDictionaryStorage.retainedCaptures(votes), [replay])
    }
}
#endif
