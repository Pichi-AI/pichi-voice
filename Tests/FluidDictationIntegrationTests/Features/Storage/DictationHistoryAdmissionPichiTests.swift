@testable import FluidVoice_Debug
import Foundation
import SwiftUI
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
        // This suite can be the first user of the shared file logger. Drain the
        // synthetic profile before removing it and restore the host descriptor.
        await DebugLogger.shared.joinForProfileTransition()
        await FileLogger.shared.suspendForProfileTransition()
        PrivateProfileStorage.select(self.previous)
        if !self.previousAdmitted { PrivateProfileStorage.closeAdmission() }
        await FileLogger.shared.activateProfile(self.previous)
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

    private func makeStore(writer: TranscriptionHistoryWriter, deleteAllAudioFiles: @escaping () -> Void) -> TranscriptionHistoryStore {
        TranscriptionHistoryStore(
            writer: writer,
            audioStore: DictationAudioHistoryStore(rootDirectory: self.root),
            deleteAllAudioFiles: deleteAllAudioFiles,
            audioBudgetBytes: { 1_000_000 },
            weekendsDontBreakStreak: { false }
        )
    }

    func testClearHistoryButtonNeedsFreshConfirmationAfterAnAudioWriterStarts() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let writer = TranscriptionHistoryWriter(defaults: try self.defaults(), url: self.root.appendingPathComponent("test.sqlite3"))
        var clears = 0
        let store = self.makeStore(writer: writer, deleteAllAudioFiles: { clears += 1 })
        try await store.waitUntilLoaded()
        store.addEntry(rawText: "example", processedText: "example", appName: "Test", windowTitle: "")
        let host = PichiMeetingUIHost(HistoryClearButton(label: Text("Clear History and Reset Stats…"), history: store),
                                      size: NSSize(width: 700, height: 240))
        defer { host.close() }
        let watchdog = PichiModalWatchdog()
        defer { watchdog.stop() }
        let name = AppLocalization.text("Clear History and Reset Stats…")
        await host.press(name)
        let initial = await host.presentedSheet(timeout: 5)
        _ = try XCTUnwrap(initial)
        let write = try store.admitRecordingWrite()
        let dismissed = await host.settle(timeout: 5) { host.window.attachedSheet == nil }
        try await write.finish()
        XCTAssertTrue(dismissed)
        XCTAssertEqual(clears, 0)
        XCTAssertEqual(store.entries.count, 1)
        await host.settle(timeout: 3) {
            AccessibilityTree.elements(labelled: name, under: host.view).first.flatMap(AccessibilityTree.isEnabled) == true
        }
        await host.press(name)
        let second = await host.presentedSheet(timeout: 5)
        let current = try XCTUnwrap(second)
        try XCTUnwrap(PichiMeetingUIHost.actionButton(in: current)).performClick(nil)
        await host.settle(timeout: 5) { store.entries.isEmpty && host.window.attachedSheet == nil }
        XCTAssertTrue(store.entries.isEmpty)
        XCTAssertEqual(clears, 1)
        await store.finishPendingWrites()
    }

    func testClearRequestCannotReachNewRowsOrPendingRecordingWriters() async throws {
        let writer = TranscriptionHistoryWriter(defaults: try self.defaults(), url: self.root.appendingPathComponent("clear.sqlite3"))
        var audioClears = 0
        let store = self.makeStore(writer: writer, deleteAllAudioFiles: { audioClears += 1 })
        try await store.waitUntilLoaded()
        XCTAssertNil(HistoryClearRequest(store))
        let first = UUID(), second = UUID()
        store.addEntry(id: first, rawText: "one", processedText: "one", appName: "Test", windowTitle: "")
        let original = try XCTUnwrap(HistoryClearRequest(store))
        XCTAssertEqual(original.count, 1)
        store.addEntry(id: second, rawText: "two", processedText: "two", appName: "Test", windowTitle: "")
        original.confirm(in: store)
        XCTAssertEqual(store.entries.map(\.id), [second, first])
        store.deleteEntry(id: first)
        original.confirm(in: store)
        XCTAssertEqual(store.entries.map(\.id), [second], "A replacement can leave the count unchanged")

        let beforeCapture = try XCTUnwrap(HistoryClearRequest(store))
        let write = try store.admitRecordingWrite()
        let blocked = HistoryClearRequest(store) == nil
        beforeCapture.confirm(in: store)
        let writerSurvived = store.hasPendingRecordingWrite(for: write.entryID)
        try await write.finish()
        XCTAssertTrue(blocked)
        XCTAssertTrue(writerSurvived)
        beforeCapture.confirm(in: store)
        XCTAssertEqual(store.entries.map(\.id), [second], "Finishing a writer cannot revive an old confirmation")
        XCTAssertEqual(audioClears, 0)

        let current = try XCTUnwrap(HistoryClearRequest(store))
        current.confirm(in: store)
        current.confirm(in: store)
        XCTAssertTrue(store.entries.isEmpty)
        XCTAssertEqual(audioClears, 1)
        await store.finishPendingWrites()
        let reloaded = try await writer.load()
        XCTAssertTrue(reloaded.isEmpty)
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

    func testRetrySavesTheOriginalDictationBeforeItCanReprocess() async throws {
        let owner = try self.profile("repeat")
        PrivateProfileStorage.select(owner)
        let folder = self.root.appendingPathComponent("blocked")
        try Data("blocked".utf8).write(to: folder)
        let queue = DispatchQueue(label: "synthetic.retry")
        let draining = self.expectation(description: "Original write and Stop retry reached the writer")
        draining.expectedFulfillmentCount = 2
        draining.assertForOverFulfill = false
        let writer = TranscriptionHistoryWriter(
            defaults: try self.defaults(),
            url: folder.appendingPathComponent("history.sqlite3"),
            profile: owner,
            queue: queue,
            didEnqueueDrain: { draining.fulfill() }
        )
        let history = TranscriptionHistoryStore(writer: writer, profile: owner, audioStore: .init(rootDirectory: self.root, profile: owner))
        let output = try PrivateDictationCaptureOutput(id: UUID(), savesHistory: true, savesAudio: false, transcriptionModel: "synthetic", history: history)
        let entryID = try XCTUnwrap(output.admission?.entryID)
        output.preserveLocalResult(text: "original words", audio: nil)
        await output.finish()
        XCTAssertTrue(output.hasPendingPersistenceRetry)

        let state = NotchContentState.shared
        let profiles = PrivateProfileService.shared
        XCTAssertTrue(profiles.installCaptureStopHandler(id: output.id) {})
        defer {
            profiles.clearCaptureStopHandler(id: output.id)
            state.clearAIProcessingFailure()
        }
        try await self.withDictationContentView(asr: ASRService()) { view in
            state.showAIProcessingFailure()
            var runs = 0
            let retry = { () -> Task<Void, Never>? in
                view.performCancellableReprocess {
                    .init(context: nil, editor: .init(window: nil), appInfo: ("Synthetic", "org.example.editor", ""), precedingText: "")
                } operation: { _ in
                    XCTAssertFalse(state.isAIProcessingFailureVisible)
                    XCTAssertFalse(output.hasPendingPersistenceRetry)
                    XCTAssertEqual(history.admittedRecordingWriteCount, 0)
                    runs += 1
                }
            }
            let unowned = retry()
            await unowned?.value
            XCTAssertNil(unowned, "A different window owns the retained recording")
            view.ownRecordingForTesting(output)

            // Hold the writer so a Stop that got there first still owns the retry when the button is pressed.
            queue.suspend()
            let stop = Task { await view.stopDictationForTesting(route: .normal) }
            await self.fulfillment(of: [draining], timeout: 5)
            let overlapping = retry()
            queue.resume()
            await stop.value
            await overlapping?.value
            XCTAssertNil(overlapping)

            await retry()?.value
            XCTAssertEqual(runs, 0)
            XCTAssertTrue(state.isAIProcessingFailureVisible)
            XCTAssertTrue(view.ownsRecordingForTesting)
            XCTAssertEqual(profiles.captureStopHandlerID, output.id)
            XCTAssertTrue(history.hasPendingRecordingWrite(for: entryID))

            try FileManager.default.removeItem(at: folder)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let work = retry()
            XCTAssertTrue(state.isAIProcessingFailureVisible, "Storage has not confirmed the retry yet")
            XCTAssertNil(retry(), "A second press cannot race the pending write")
            await work?.value
            XCTAssertEqual(runs, 1)
            XCTAssertFalse(view.ownsRecordingForTesting)
            XCTAssertNil(profiles.captureStopHandlerID)
            let rows = try await writer.load()
            XCTAssertEqual(rows.map(\.id), [entryID])
            XCTAssertEqual(rows.map(\.rawText), ["original words"])
        }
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
