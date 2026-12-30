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
        tracker.beginObservingInsertion(heard, targetPID: nil, learningRecording: recording, historyCorrection: row)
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
