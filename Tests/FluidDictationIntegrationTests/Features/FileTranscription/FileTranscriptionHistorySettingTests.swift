@testable import FluidVoice_Debug
import Foundation
import XCTest

/// "Save Transcription History" covers transcribed files: nothing is written while it is off,
/// the result stays usable until quit, and results saved earlier are left alone.
@MainActor
final class FileTranscriptionHistorySettingTests: XCTestCase {
    private let historyKey = "FileTranscriptionHistoryEntries"
    private let settingKey = "SaveTranscriptionHistory"

    private func withStore(_ body: (FileTranscriptionHistoryStore, UserDefaults, PrivateProfileDefaults) throws -> Void) throws {
        let suite = "FileHistorySetting.\(UUID().uuidString)"
        let backing = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { backing.removePersistentDomain(forName: suite) }
        let defaults = PrivateProfileDefaults(guestDefaults: backing)
        try body(FileTranscriptionHistoryStore(defaults: defaults), backing, defaults)
    }

    /// The path a real import takes: admitted when it starts, committed when it finishes.
    @discardableResult
    private func transcribe(
        _ name: String,
        into store: FileTranscriptionHistoryStore,
        whileRunning: () -> Void = {}
    ) throws -> UUID {
        let admission = try store.admitWrite()
        defer { admission.finish() }
        whileRunning()
        try store.addEntry(TranscriptionResult(
            id: admission.entryID,
            text: "Words of \(name)",
            confidence: 1,
            duration: 1,
            processingTime: 1,
            fileName: name
        ), admission: admission)
        return admission.entryID
    }

    private func written(_ backing: UserDefaults) throws -> [String] {
        let data = try XCTUnwrap(backing.data(forKey: self.historyKey))
        return try JSONDecoder().decode([FileTranscriptionEntry].self, from: data).map(\.fileName)
    }

    func testNothingIsWrittenWhileHistoryIsOffAndSavedResultsStay() throws {
        try self.withStore { store, backing, defaults in
            let saved = try self.transcribe("saved.wav", into: store)
            let bytes = try XCTUnwrap(backing.data(forKey: self.historyKey))
            backing.set(false, forKey: self.settingKey)
            let unsaved = try self.transcribe("private.wav", into: store)

            XCTAssertEqual(store.entries.map(\.id), [unsaved, saved])
            XCTAssertEqual(store.entries.map(\.isSessionOnly), [true, false])
            XCTAssertEqual(store.selectedEntryID, unsaved, "The result is still shown")
            XCTAssertEqual(backing.data(forKey: self.historyKey), bytes, "Saved history is not rewritten or removed")

            store.renameEntry(id: unsaved, to: "Private call")
            store.renameEntry(id: saved, to: "Kept call")
            XCTAssertEqual(try self.written(backing), ["saved.wav"], "Later edits do not write the unsaved result")
            XCTAssertEqual(FileTranscriptionHistoryStore(defaults: defaults).entries.map(\.id), [saved], "Gone after a restart")

            backing.set(true, forKey: self.settingKey)
            try self.transcribe("later.wav", into: store)
            XCTAssertEqual(try self.written(backing), ["later.wav", "saved.wav"], "Turning history on saves new results only")
        }
    }

    func testHistoryOffAtTheStartOrTheEndOfAJobKeepsItOffDisk() throws {
        try self.withStore { store, backing, _ in
            try self.transcribe("off-during.wav", into: store) { backing.set(false, forKey: self.settingKey) }
            try self.transcribe("on-during.wav", into: store) { backing.set(true, forKey: self.settingKey) }
            XCTAssertNil(backing.data(forKey: self.historyKey))
            XCTAssertEqual(store.entries.map(\.isSessionOnly), [true, true])
        }
    }

    func testUnsavedResultsNeverPushSavedOnesOutOfHistory() throws {
        try self.withStore { store, backing, _ in
            for index in 0..<50 { try self.transcribe("saved-\(index).wav", into: store) }
            backing.set(false, forKey: self.settingKey)
            for index in 0..<51 { try self.transcribe("private-\(index).wav", into: store) }
            XCTAssertEqual(store.entries.filter { !$0.isSessionOnly }.count, 50)
            XCTAssertEqual(store.entries.filter(\.isSessionOnly).count, 50)
            try store.deleteEntry(id: XCTUnwrap(store.entries.first?.id))
            XCTAssertEqual(try self.written(backing).count, 50)
        }
    }

    /// A backup is a file, so it holds the saved history and nothing the setting kept off the disk.
    func testABackupLeavesOutResultsThatAreNotSaved() throws {
        try self.withStore { store, backing, _ in
            try self.transcribe("saved.wav", into: store)
            backing.set(false, forKey: self.settingKey)
            try self.transcribe("private.wav", into: store)
            XCTAssertEqual(store.entries.count, 2)
            XCTAssertEqual(store.makeBackupPayload().map(\.fileName), ["saved.wav"])
        }
    }

    /// Nothing else holds an unsaved result, so restoring a backup keeps it, and keeps it off the disk.
    func testRestoringABackupKeepsResultsThatAreNotSaved() throws {
        try self.withStore { store, backing, _ in
            let saved = try self.transcribe("saved.wav", into: store)
            let backup = store.makeBackupPayload()
            try self.transcribe("later.wav", into: store)
            backing.set(false, forKey: self.settingKey)
            let unsaved = try self.transcribe("private.wav", into: store)

            store.restore(from: backup)
            XCTAssertEqual(store.entries.map(\.id), [unsaved, saved], "Newest first, and the saved list is the backup's")
            XCTAssertEqual(store.entries.map(\.isSessionOnly), [true, false])
            XCTAssertEqual(try self.written(backing), ["saved.wav"])

            store.restore(from: [])
            XCTAssertEqual(store.entries.map(\.id), [unsaved])
            XCTAssertEqual(try self.written(backing), [])
        }
    }

    /// The store reads the setting by key; this fails if the switch ever writes another one.
    func testTheSettingsSwitchIsTheValueTheStoreReads() {
        let original = SettingsStore.shared.saveTranscriptionHistory
        defer { SettingsStore.shared.saveTranscriptionHistory = original }
        for value in [false, true] {
            SettingsStore.shared.saveTranscriptionHistory = value
            XCTAssertEqual(PrivateProfileDefaults.shared.object(forKey: self.settingKey) as? Bool, value)
        }
    }
}
