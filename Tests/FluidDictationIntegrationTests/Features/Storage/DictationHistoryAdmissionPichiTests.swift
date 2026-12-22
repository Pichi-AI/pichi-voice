@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Pichi: a dictation recording owns an admission into its profile's history. Audio-only recordings keep their
/// real empty text and the exact reserved WAV, and a hidden recording that failed to persist can be retried
/// from its admission. The same contracts run as standalone probes in `AdmittedHistoryWritesTests.swift` and
/// `PrivateDictationCaptureOutputTests.swift`; this runs them in the XCTest host.
@MainActor
final class DictationHistoryAdmissionPichiTests: XCTestCase {
    private var root: URL!
    private var domains: [String] = []
    private var previous: PrivateProfileSnapshot!
    private var previousAdmitted = true

    override func setUp() async throws {
        self.root = FileManager.default.temporaryDirectory
            .appendingPathComponent("DictationHistoryAdmissionPichiTests-\(UUID().uuidString)", isDirectory: true)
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

    private func defaults() throws -> UserDefaults {
        let name = "synthetic.dictation-history-admission.\(UUID())"
        self.domains.append(name)
        return try XCTUnwrap(UserDefaults(suiteName: name))
    }

    private func profile(_ name: String) throws -> PrivateProfileSnapshot {
        let generation = UUID()
        let context = AccountContext(
            identity: .init(issuer: "https://synthetic.invalid", subject: UUID().uuidString + name, internalUserID: name),
            organizationID: "org", workspaceID: "workspace", generation: generation
        )
        return try PrivateProfileStorage.proposed(context: context, generation: generation, legacyRootDirectory: self.root)
    }

    /// A recording that has audio but no recognized text still gets its history row, with the exact reserved WAV.
    func testAudioOnlyRecordingCreatesItsRowFromTheRecoveryTimestamp() async throws {
        let owner = try self.profile("audio-only")
        PrivateProfileStorage.select(owner)
        let fixtureRoot = owner.rootDirectory.appendingPathComponent("audio-only-fixture")
        let writer = TranscriptionHistoryWriter(defaults: try self.defaults(), url: fixtureRoot.appendingPathComponent("history.sqlite3"), profile: owner)
        let audioStore = DictationAudioHistoryStore(rootDirectory: fixtureRoot, profile: owner)
        let history = TranscriptionHistoryStore(writer: writer, profile: owner, audioStore: audioStore)
        try await history.waitUntilLoaded()

        let pcm = DictationAudioSnapshot(samples: [0.125, -0.125], sampleRate: 16_000, channels: 1)
        let timestamp = Date(timeIntervalSince1970: 300)
        let output = try PrivateDictationCaptureOutput(id: UUID(), savesHistory: true, savesAudio: true,
                                                       transcriptionModel: "synthetic", history: history)
        output.preserveLocalResult(text: " \n ", audio: pcm, timestamp: timestamp)
        await output.finish()

        let rows = try await writer.load()
        XCTAssertEqual(rows.count, 1)
        let row = try XCTUnwrap(rows.first)
        XCTAssertEqual(row.rawText, "")
        XCTAssertEqual(row.processedText, "", "Audio-only recovery invents no transcript")
        XCTAssertEqual(row.timestamp, timestamp, "The row takes the recording's own time")
        XCTAssertFalse(row.wasAIProcessed)
        let metadata = try XCTUnwrap(row.audio, "The validated original audio stays reachable through history metadata")
        let wav = fixtureRoot.appendingPathComponent("DictationAudioHistory").appendingPathComponent(metadata.fileName)
        XCTAssertEqual(try Data(contentsOf: wav).count, metadata.byteCount, "The row references its exact reserved WAV")
        XCTAssertEqual(history.admittedRecordingWriteCount, 0, "Finishing releases the admission")
    }

    /// A hidden recording that could not be written keeps its admission, blocks retirement of the profile, and
    /// can retry through the same admission once storage works again.
    func testHiddenRecordingThatFailedToPersistRetriesFromItsAdmission() async throws {
        let owner = try self.profile("retry")
        PrivateProfileStorage.select(owner)
        let retryRoot = self.root.appendingPathComponent("blocked-recording")
        try Data("synthetic".utf8).write(to: retryRoot)
        let writer = TranscriptionHistoryWriter(defaults: try self.defaults(), url: retryRoot.appendingPathComponent("history.sqlite3"), profile: owner)
        let history = TranscriptionHistoryStore(writer: writer, profile: owner,
                                                audioStore: .init(rootDirectory: owner.rootDirectory, profile: owner))
        do {
            try await history.waitUntilLoaded()
            XCTFail("A file where the folder belongs must fail loading")
        } catch {}

        let admission = try history.admitRecordingWrite()
        PrivateProfileStorage.conceal(generation: UUID())
        history.addEntry(id: admission.entryID, rawText: "retry raw", processedText: "retry preserved",
                         appName: "synthetic", windowTitle: "synthetic", admission: admission)
        do {
            try await admission.finish()
            XCTFail("Broken storage must keep the admission for a retry")
        } catch {}
        XCTAssertEqual(history.admittedRecordingWriteCount, 1, "A failed hidden recording stays admitted")
        do {
            try await history.prepareForProfileTransition()
            XCTFail("A pending hidden recording must block retirement")
        } catch {
            XCTAssertEqual(error as? AccountError, .busy)
        }

        try FileManager.default.removeItem(at: retryRoot)
        try FileManager.default.createDirectory(at: retryRoot, withIntermediateDirectories: true)
        try await admission.retryPersistence()
        XCTAssertEqual(history.admittedRecordingWriteCount, 0, "The exact retained recording is written and released")
        try await history.prepareForProfileTransition()
        PrivateProfileStorage.select(owner)
        let rows = try await writer.load()
        XCTAssertEqual(rows.map(\.processedText), ["retry preserved"], "The retried payload is recoverable from its original storage")
    }
}
