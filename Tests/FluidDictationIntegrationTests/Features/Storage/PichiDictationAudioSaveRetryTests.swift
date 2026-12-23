@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Pichi: a dictation whose audio could not be saved keeps its admission and its exact audio, reports that it
/// needs a retry, and attaches the same audio to the same history row once storage works again.
@MainActor
final class PichiDictationAudioSaveRetryTests: XCTestCase {
    private var root: URL!
    private var domains: [String] = []
    private var previous: PrivateProfileSnapshot!
    private var previousAdmitted = true

    override func setUp() async throws {
        self.root = FileManager.default.temporaryDirectory
            .appendingPathComponent("PichiDictationAudioSaveRetryTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: self.root, withIntermediateDirectories: true)
        self.previous = PrivateProfileStorage.current
        self.previousAdmitted = PrivateProfileStorage.acceptsNewWork
    }

    override func tearDown() async throws {
        PrivateProfileStorage.select(self.previous)
        if !self.previousAdmitted { PrivateProfileStorage.closeAdmission() }
        for domain in self.domains { UserDefaults.standard.removePersistentDomain(forName: domain) }
        try? FileManager.default.removeItem(at: self.root)
    }

    private func profile(_ name: String) throws -> PrivateProfileSnapshot {
        let generation = UUID()
        let context = AccountContext(
            identity: .init(issuer: "https://synthetic.invalid", subject: UUID().uuidString + name, internalUserID: name),
            organizationID: "org", workspaceID: "workspace", generation: generation
        )
        return try PrivateProfileStorage.proposed(context: context, generation: generation, legacyRootDirectory: self.root)
    }

    func testAudioThatFailedToSaveIsAttachedByTheRetryOfTheSameRecording() async throws {
        let owner = try self.profile("audio-retry")
        PrivateProfileStorage.select(owner)
        let name = "synthetic.audio-save-retry.\(UUID())"
        self.domains.append(name)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let writer = TranscriptionHistoryWriter(
            defaults: defaults, url: self.root.appendingPathComponent("history/history.sqlite3"), profile: owner
        )
        // A file where the audio folder belongs makes every save fail until it is removed.
        let audioRoot = self.root.appendingPathComponent("audio-root")
        try Data("blocked".utf8).write(to: audioRoot)
        let history = TranscriptionHistoryStore(writer: writer, profile: owner,
                                                audioStore: DictationAudioHistoryStore(rootDirectory: audioRoot, profile: owner))
        try await history.waitUntilLoaded()

        let pcm = DictationAudioSnapshot(samples: [0.125, -0.125, 0.25, -0.25], sampleRate: 16_000, channels: 1, wordTimes: "20 45")
        let timestamp = Date(timeIntervalSince1970: 500)
        let output = try PrivateDictationCaptureOutput(id: UUID(), savesHistory: true, savesAudio: true,
                                                       transcriptionModel: "synthetic", history: history)
        output.preserveLocalResult(text: "spoken words", audio: pcm, timestamp: timestamp)

        let firstAttempt = await output.finish()
        XCTAssertFalse(firstAttempt, "A recording whose audio failed to save must be retried, not completed")
        XCTAssertEqual(history.admittedRecordingWriteCount, 1, "The recording keeps its admission")

        try FileManager.default.removeItem(at: audioRoot)
        try FileManager.default.createDirectory(at: audioRoot, withIntermediateDirectories: true)
        let retried = await output.finish()
        XCTAssertTrue(retried, "The retry saves the retained audio")
        XCTAssertEqual(history.admittedRecordingWriteCount, 0, "A finished recording releases its admission")

        let rows = try await writer.load()
        XCTAssertEqual(rows.count, 1)
        let row = try XCTUnwrap(rows.first)
        XCTAssertEqual(row.processedText, "spoken words")
        let metadata = try XCTUnwrap(row.audio, "The row references the retried audio")
        let wav = audioRoot.appendingPathComponent("DictationAudioHistory").appendingPathComponent(metadata.fileName)
        XCTAssertEqual(try Data(contentsOf: wav).count, metadata.byteCount, "The audio on disk is the retained recording")
        XCTAssertEqual(metadata.wordTimes, "20 45", "A click on a word plays from it for as long as the recording exists")
    }

    func testARecordingSavedWithoutWordTimesIsStillRead() throws {
        let saved = #"{"fileName":"a.wav","durationMilliseconds":900,"byteCount":44,"sampleRate":16000,"channels":1,"model":"synthetic"}"#
        let metadata = try JSONDecoder().decode(DictationAudioMetadata.self, from: Data(saved.utf8))
        XCTAssertEqual(metadata.durationMilliseconds, 900)
        XCTAssertNil(metadata.wordTimes)
        let written = try JSONEncoder().encode(metadata)
        XCTAssertFalse(String(decoding: written, as: UTF8.self).contains("wordTimes"), "An older version reads it as before")
    }
}
