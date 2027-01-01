@testable import FluidVoice_Debug
import Foundation
import XCTest

@MainActor
final class PronunciationRollbackTests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let entry = UUID()
    private var fileURL: URL { self.directory.appendingPathComponent("profiles.json") }

    private func capture() -> PronunciationEnrollmentCapture {
        var capture = PronunciationEnrollmentCapture(values: [1, 0], sourceFrameCount: 1, modelKey: "synthetic")
        capture.pendingInspection = DictionaryAudioInspection(
            samples: [Float](repeating: 0.25, count: 1280),
            recordedSampleCount: 1280,
            frames: [.init(offset: 0, frameDuration: 0.08, hiddenSize: 2, values: [1, 0])],
            words: [],
            selectedStart: 0,
            selectedEnd: 0.08
        )
        return capture
    }

    private func learn(_ store: PronunciationDictionaryStore, evidenceID: UUID,
                       entryID: UUID? = nil, label: String = "Probe", replacing: (entryID: UUID, evidenceID: UUID)? = nil,
                       recordingID: UUID = UUID(), heard: String = "heard", offset: Int = 0,
                       confirm: (@MainActor @Sendable (Bool) async throws -> Void)? = nil) async throws {
        let evidence = DictionaryLearningAudioEvidence(
            recordingID: recordingID,
            modelKey: "synthetic",
            observedText: heard,
            sourceWordRange: 0..<1,
            sourceSampleRange: offset..<(offset + 3),
            focalSampleRange: 1..<3,
            samples: [0, 0.2, -0.5]
        )
        let inserted = try await store.learnOriginalAudio(
            entryID: entryID ?? self.entry,
            label: label,
            evidenceID: evidenceID,
            evidence: evidence,
            capture: self.capture(),
            expectedRevision: store.revision(for: entryID ?? self.entry),
            replacing: replacing,
            confirmPublication: confirm
        )
        XCTAssertTrue(inserted)
    }

    private func fullStore() async throws -> PronunciationDictionaryStore {
        let store = PronunciationDictionaryStore(fileURL: self.fileURL)
        for _ in 0..<10 {
            try await self.learn(store, evidenceID: UUID())
        }
        return store
    }

    private func files() throws -> [String: Data] {
        var result: [String: Data] = [:]
        for name in try FileManager.default.subpathsOfDirectory(atPath: self.directory.path) {
            let url = self.directory.appendingPathComponent(name)
            if try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
                result[name] = try Data(contentsOf: url)
            }
        }
        return result
    }

    private func reloaded() async -> [PronunciationDictionaryProfile] {
        await PronunciationDictionaryStore(fileURL: self.fileURL).allProfiles()
    }

    func testUndoAfterReopeningKeepsIndependentRecordingsAndManualAudioAtCapacity() async throws {
        try await self.verifyUndoAfterReopening(recordingCount: 3, lastVariant: 6)
    }

    func testUndoPreservesRecentVotesWhenSevenRecordingsCompeteForSpace() async throws {
        try await self.verifyUndoAfterReopening(recordingCount: 7, lastVariant: 0)
    }

    private func verifyUndoAfterReopening(recordingCount: Int, lastVariant: Int) async throws {
        defer { try? FileManager.default.removeItem(at: self.directory) }
        let store = PronunciationDictionaryStore(fileURL: self.fileURL)
        let recordings = (0..<recordingCount).map { _ in UUID() }
        try await store.upsert(
            dictionaryEntryID: self.entry,
            label: "Probe",
            modelKey: "synthetic",
            enrollments: (0..<3).map { _ in self.capture() },
            automaticMatchingEnabled: true
        )
        for (index, id) in recordings.dropLast().enumerated() {
            try await self.learn(store, evidenceID: UUID(), recordingID: id, heard: "earlier\(index)")
        }
        let lastID = try XCTUnwrap(recordings.last)
        for index in 0...lastVariant {
            try await self.learn(
                store,
                evidenceID: UUID(),
                recordingID: lastID,
                heard: "variant\(index)",
                offset: index * 4
            )
        }
        let before = await self.reloaded()
        let original = PronunciationDictionaryStore.transferCaptures(try XCTUnwrap(before.first))
        XCTAssertEqual(original.count, recordingCount + 3)
        let prior = Array(original.prefix(6))
        XCTAssertEqual(prior.compactMap(\.sourceRecordingID), Array(recordings.reversed().prefix(3)))
        let extra = UUID()
        // The new confirmation and the last occurrence of the previous recording
        // share a spelling. Undo must restore the exact same audio, even after restart.
        try await self.learn(store, evidenceID: extra, heard: "VARIANT\(lastVariant)!")
        let reopened = PronunciationDictionaryStore(fileURL: self.fileURL)
        let saved = await reopened.allProfiles()
        let captures = try XCTUnwrap(saved.first?.enrollments)
        XCTAssertEqual(captures.count, 10)
        let newest = try XCTUnwrap(captures.last)
        XCTAssertEqual(newest.originalAudioID, extra)
        try await reopened.removeSavedSample(newest, dictionaryEntryID: self.entry, expectedProfileLabel: "Probe")

        let finalStore = PronunciationDictionaryStore(fileURL: self.fileURL)
        let profiles = await finalStore.allProfiles()
        let profile = try XCTUnwrap(profiles.first)
        XCTAssertEqual(profile.enrollments, Array(captures.dropLast()))
        let transferred = PronunciationDictionaryStore.transferCaptures(profile)
        XCTAssertEqual(transferred.count, min(recordingCount, 6) + 3)
        XCTAssertEqual(Array(transferred.prefix(6)), prior)
        XCTAssertEqual(GigaAMEncoderDictionaryStorage.retainedCaptures(profile.enrollments), transferred)
        for sample in profile.enrollments {
            let samples = try await finalStore.savedAudioSamples(for: sample, dictionaryEntryID: self.entry, expectedProfileLabel: "Probe")
            XCTAssertEqual(samples, sample.isManualReference ? [Float](repeating: 0.25, count: 1280) : [0.2, -0.5])
        }
    }

    func testUndoRestoresAnOlderClipWithoutRecordingMetadataAndItsAudio() async throws {
        defer { try? FileManager.default.removeItem(at: self.directory) }
        let store = PronunciationDictionaryStore(fileURL: self.fileURL)
        for index in 0..<9 {
            try await self.learn(store, evidenceID: UUID(), heard: "context\(index)")
        }
        let previousID = UUID()
        try await self.learn(store, evidenceID: previousID, heard: "word")

        // Older profiles have a playable clip but no recording identity or time range.
        struct Saved: Codable {
            let version: Int
            var profiles: [PronunciationDictionaryProfile]
        }
        var saved = try JSONDecoder().decode(Saved.self, from: Data(contentsOf: self.fileURL))
        let original = try XCTUnwrap(saved.profiles.first)
        let index = try XCTUnwrap(original.enrollments.firstIndex { $0.originalAudioID == previousID })
        saved.profiles[0].enrollments[index].sourceRecordingID = nil
        saved.profiles[0].enrollments[index].sourceFocalRange = nil
        try JSONEncoder().encode(saved).write(to: self.fileURL, options: .atomic)

        let reopened = PronunciationDictionaryStore(fileURL: self.fileURL)
        let profiles = await reopened.allProfiles()
        let before = try XCTUnwrap(profiles.first)
        let clip = try XCTUnwrap(before.matchingEnrollments.last)
        XCTAssertEqual(clip.originalAudioID, previousID)
        let prior = Array(GigaAMEncoderDictionaryStorage.retainedCaptures(before.enrollments).prefix(3))
        let added = UUID()
        try await self.learn(reopened, evidenceID: added, heard: "WORD!")
        let undo = PronunciationDictionaryStore(fileURL: self.fileURL)
        let updated = await undo.allProfiles()
        let samples = try XCTUnwrap(updated.first?.enrollments)
        XCTAssertEqual(samples.count, 10)
        let newest = try XCTUnwrap(samples.last)
        XCTAssertEqual(newest.originalAudioID, added)
        try await undo.removeSavedSample(newest, dictionaryEntryID: self.entry, expectedProfileLabel: "Probe")

        let finalStore = PronunciationDictionaryStore(fileURL: self.fileURL)
        let result = await finalStore.allProfiles()
        let after = try XCTUnwrap(result.first)
        XCTAssertEqual(after.matchingEnrollments, before.matchingEnrollments)
        XCTAssertEqual(Array(GigaAMEncoderDictionaryStorage.retainedCaptures(after.enrollments).prefix(3)), prior)
        let audio = try await finalStore.savedAudioSamples(for: clip, dictionaryEntryID: self.entry, expectedProfileLabel: "Probe")
        XCTAssertEqual(audio, [0.2, -0.5])
    }

    func testFailedProfileWriteAtCapacityKeepsAllFilesAndReleasesNewEvidence() async throws {
        defer { try? FileManager.default.removeItem(at: self.directory) }
        let store = try await self.fullStore()
        let original = await store.allProfiles()
        let before = try self.files()
        let backup = self.directory.appendingPathComponent("original.json")
        try FileManager.default.moveItem(at: self.fileURL, to: backup)
        try FileManager.default.createDirectory(at: self.fileURL, withIntermediateDirectories: false)
        do {
            try await self.learn(store, evidenceID: UUID())
            XCTFail("The directory must block the profile write")
        } catch {
            XCTAssertTrue(try self.fileURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true)
        }
        try FileManager.default.removeItem(at: self.fileURL)
        try FileManager.default.moveItem(at: backup, to: self.fileURL)
        let cached = await store.allProfiles()
        let reloaded = await self.reloaded()
        XCTAssertEqual(cached, original)
        XCTAssertEqual(reloaded, original)
        XCTAssertEqual(try self.files(), before)
    }

    /// The replaced sample and the one the history limit displaces both stay, with the same ID or another one.
    func testRejectedReplacementKeepsTheOtherWordAtCapacity() async throws {
        defer { try? FileManager.default.removeItem(at: self.directory) }
        let store = try await self.fullStore()
        for keepsID in [false, true] {
            let other = UUID(), old = UUID()
            try await self.learn(store, evidenceID: old, entryID: other, label: "Other")
            let original = await store.allProfiles()
            let files = try self.files()
            let next = keepsID ? old : UUID()
            do {
                try await self.learn(store, evidenceID: next, replacing: (other, old)) { replaced in
                    XCTAssertTrue(replaced)
                    throw CancellationError()
                }
                XCTFail("A rejected spelling must not publish its recording")
            } catch is CancellationError {}
            let cached = await store.allProfiles()
            let reloaded = await self.reloaded()
            XCTAssertEqual(cached, original)
            XCTAssertEqual(reloaded, original)
            XCTAssertEqual(try self.files(), files)
            try await self.learn(store, evidenceID: next, replacing: (other, old))
            let moved = await self.reloaded()
            XCTAssertFalse(moved.contains { $0.dictionaryEntryID == other })
            XCTAssertEqual(moved.first?.enrollments.last?.originalAudioID, next)
            XCTAssertEqual(try self.files().count, files.count - 2)
        }
    }

    func testFailedProfileWriteKeepsTheSampleBeingReplaced() async throws {
        defer { try? FileManager.default.removeItem(at: self.directory) }
        let store = PronunciationDictionaryStore(fileURL: self.fileURL)
        let other = UUID(), old = UUID()
        try await self.learn(store, evidenceID: old, entryID: other, label: "Other")
        let original = await store.allProfiles()
        let before = try self.files()
        let backup = self.directory.appendingPathComponent("original.json")
        for next in [old, UUID()] {
            try FileManager.default.moveItem(at: self.fileURL, to: backup)
            try FileManager.default.createDirectory(at: self.fileURL, withIntermediateDirectories: false)
            do {
                try await self.learn(store, evidenceID: next, replacing: (other, old))
                XCTFail("The directory must block the profile write")
            } catch {
                XCTAssertTrue(try self.fileURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true)
            }
            try FileManager.default.removeItem(at: self.fileURL)
            try FileManager.default.moveItem(at: backup, to: self.fileURL)
            let cached = await store.allProfiles()
            XCTAssertEqual(cached, original)
            XCTAssertEqual(try self.files(), before)
        }
    }

    func testConfirmationRespectsAnEditOfTheReplacedWord() async throws {
        defer { try? FileManager.default.removeItem(at: self.directory) }
        for deletes in [false, true] {
            let store = PronunciationDictionaryStore(fileURL: self.fileURL)
            let other = UUID(), old = UUID()
            try await self.learn(store, evidenceID: old, entryID: other, label: "Other")
            do {
                try await self.learn(store, evidenceID: old, replacing: (other, old)) { _ in
                    if deletes {
                        try await store.delete(dictionaryEntryID: other)
                    } else {
                        try await store.updateLabel(dictionaryEntryID: other, label: "Renamed")
                    }
                }
                XCTFail("An edit made during confirmation was overwritten")
            } catch PronunciationDictionaryStoreError.staleEvidence {}
            let reloaded = await self.reloaded()
            XCTAssertEqual(reloaded.map(\.label), deletes ? [] : ["Renamed"])
            XCTAssertEqual(try self.files().count, deletes ? 1 : 3)
            if !deletes { try await store.delete(dictionaryEntryID: other) }
        }
    }

    func testCancelledPublicationKeepsEveryFileAtCapacity() async throws {
        defer { try? FileManager.default.removeItem(at: self.directory) }
        let store = try await self.fullStore()
        let original = await store.allProfiles()
        let files = try self.files()
        XCTAssertEqual(files.count, 21)
        let publication = Task {
            try await self.learn(store, evidenceID: UUID()) { _ in
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        do {
            try await publication.value
            XCTFail("A cancelled publication must not commit")
        } catch is CancellationError {}
        let reloaded = await self.reloaded()
        XCTAssertEqual(reloaded, original)
        XCTAssertEqual(try self.files(), files)
    }

    func testPublicationAtCapacityKeepsNewClipAndReleasesDisplacedFiles() async throws {
        defer { try? FileManager.default.removeItem(at: self.directory) }
        let store = try await self.fullStore()
        let original = await store.allProfiles()
        let evidence = UUID()
        try await self.learn(store, evidenceID: evidence)
        let inserted = await store.allProfiles()
        let reloaded = await self.reloaded()
        XCTAssertEqual(reloaded, inserted)
        XCTAssertNotEqual(reloaded.first?.enrollments.first, original.first?.enrollments.first)
        XCTAssertEqual(reloaded.first?.enrollments.count, 10)
        XCTAssertEqual(reloaded.first?.enrollments.last?.originalAudioID, evidence)
        XCTAssertEqual(try self.files().count, 21)
    }

    func testRepeatedIDStillPointsToAReadableFileForOlderReadersAndAfterReopening() async throws {
        defer { try? FileManager.default.removeItem(at: self.directory) }
        let store = PronunciationDictionaryStore(fileURL: self.fileURL)
        let first = UUID(), approval = UUID()
        try await self.learn(store, evidenceID: approval)
        let before = try self.files()
        let originalPath = "pronunciation-audio/\(approval.uuidString).json"
        XCTAssertNotNil(before[originalPath])
        try await self.learn(store,
            evidenceID: approval,
            entryID: first,
            label: "Replacement",
            replacing: (self.entry, approval))
        let active = try self.files()
        XCTAssertNil(active[originalPath])
        XCTAssertEqual(active.count, 3)

        // A v1 reader only uses originalAudioID. It must find both the file and
        // the same physical ID embedded in the file, even after orphan cleanup.
        struct V1Capture: Decodable { let originalAudioID: UUID }
        struct V1Record: Decodable { let entryID: UUID; let evidenceID: UUID }
        let reopened = await self.reloaded()
        let capture = try XCTUnwrap(reopened.first?.enrollments.first)
        let v1 = try JSONDecoder().decode(V1Capture.self, from: JSONEncoder().encode(capture))
        XCTAssertEqual(capture.originalAudioID, approval)
        XCTAssertNotEqual(v1.originalAudioID, approval)
        let path = "pronunciation-audio/\(v1.originalAudioID.uuidString).json"
        let record = try JSONDecoder().decode(V1Record.self, from: XCTUnwrap(active[path]))
        XCTAssertEqual(record.entryID, first)
        XCTAssertEqual(record.evidenceID, v1.originalAudioID)
        let old = Date(timeIntervalSinceNow: -120)
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: self.directory.appendingPathComponent(path).path)
        let next = PronunciationDictionaryStore(fileURL: self.fileURL)
        let samples = try await next.savedAudioSamples(for: capture, dictionaryEntryID: first, expectedProfileLabel: "Replacement")
        XCTAssertEqual(samples, [0.2, -0.5])
        try await next.delete(dictionaryEntryID: first)
        XCTAssertEqual(try self.files().count, 1)
    }

    func testStaleStoreCannotOverwriteNewerAudioForTheSameApproval() async throws {
        defer { try? FileManager.default.removeItem(at: self.directory) }
        let store = PronunciationDictionaryStore(fileURL: self.fileURL)
        let old = UUID()
        try await self.learn(store, evidenceID: old)
        let stale = PronunciationDictionaryStore(fileURL: self.fileURL)
        _ = await stale.allProfiles()
        let other = UUID()
        try await self.learn(store,
            evidenceID: old,
            entryID: other,
            label: "New",
            replacing: (self.entry, old))
        let before = try self.files()
        do {
            try await stale.updateLabel(dictionaryEntryID: self.entry, label: "Old")
            XCTFail("An out-of-date rename resurrected the earlier word")
        } catch PronunciationDictionaryStoreError.staleEvidence {}
        let reloaded = await stale.allProfiles()
        XCTAssertEqual(reloaded.map(\.dictionaryEntryID), [other])
        XCTAssertEqual(try self.files(), before)
    }

    func testEmptyStoreCannotOverwriteAnApprovalCreatedAfterItLoaded() async throws {
        defer { try? FileManager.default.removeItem(at: self.directory) }
        let stale = PronunciationDictionaryStore(fileURL: self.fileURL)
        let empty = await stale.allProfiles()
        XCTAssertTrue(empty.isEmpty)
        let other = PronunciationDictionaryStore(fileURL: self.fileURL)
        let id = UUID()
        try await self.learn(other, evidenceID: id)
        let before = try self.files()
        do {
            try await self.learn(stale, evidenceID: id, entryID: UUID())
            XCTFail("A stale empty snapshot displaced a new audio file")
        } catch PronunciationDictionaryStoreError.staleEvidence {}
        let actual = await stale.allProfiles()
        XCTAssertEqual(actual.map(\.dictionaryEntryID), [self.entry])
        XCTAssertEqual(try self.files(), before)
    }

    func testUnrecognizedMetadataIsPreservedUntilItCanBeRead() async throws {
        defer { try? FileManager.default.removeItem(at: self.directory) }
        try FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
        try Data(#"{"version":2,"profiles":[]}"#.utf8).write(to: self.fileURL)
        let before = try self.files()
        let store = PronunciationDictionaryStore(fileURL: self.fileURL)
        do {
            try await self.learn(store, evidenceID: UUID())
            XCTFail("An unsupported file was replaced with an empty v1 dictionary")
        } catch let error as CocoaError { XCTAssertEqual(error.code, .fileReadCorruptFile) }
        XCTAssertEqual(try self.files(), before)
    }

    func testApprovingAnotherWordKeepsAnUnrelatedDeletionMadeDuringTheDecision() async throws {
        defer { try? FileManager.default.removeItem(at: self.directory) }
        let store = PronunciationDictionaryStore(fileURL: self.fileURL)
        let original = UUID()
        try await self.learn(store, evidenceID: original)
        let old = await store.allProfiles()
        let clip = try XCTUnwrap(old.first?.enrollments.first)
        let next = UUID(), newID = UUID()
        let oldEntry = self.entry
        try await self.learn(store, evidenceID: newID, entryID: next) { _ in
            try await store.removeSavedSample(clip, dictionaryEntryID: oldEntry, expectedProfileLabel: "Probe")
        }
        let reloaded = await self.reloaded()
        XCTAssertEqual(reloaded.map(\.dictionaryEntryID), [next])
        XCTAssertEqual(reloaded.first?.enrollments.first?.originalAudioID, newID)
        XCTAssertEqual(try self.files().count, 3)
    }

    func testMovingAnApprovalPreservesNewerUnrelatedEditsAndDoesNotUndoAnExplicitDeletion() async throws {
        defer { try? FileManager.default.removeItem(at: self.directory) }
        let store = PronunciationDictionaryStore(fileURL: self.fileURL)
        let next = UUID(), unrelated = UUID(), id = UUID()
        try await self.learn(store, evidenceID: id)
        let previous = self.entry
        let manual = PronunciationEnrollmentCapture(values: [1, 0], sourceFrameCount: 1, modelKey: "synthetic")
        try await self.learn(store,
            evidenceID: id,
            entryID: next,
            label: "Revised",
            replacing: (previous, id)) { _ in
                try await store.upsert(dictionaryEntryID: unrelated, label: "Independent", modelKey: "synthetic", enrollments: [manual])
            }
        let after = await self.reloaded()
        XCTAssertEqual(Set(after.map(\.dictionaryEntryID)), [next, unrelated])
        let moved = try XCTUnwrap(after.first { $0.dictionaryEntryID == next }?.enrollments.first)
        let audio = try await store.originalAudioSamples(for: moved, entryID: next)
        XCTAssertEqual(audio, [0.2, -0.5])
        do {
            try await self.learn(store, evidenceID: id, replacing: (next, id)) { _ in
                try await store.delete(dictionaryEntryID: next)
            }
            XCTFail("An approval explicitly removed during confirmation was resurrected")
        } catch PronunciationDictionaryStoreError.staleEvidence {}
        let remaining = await self.reloaded()
        XCTAssertEqual(remaining.map(\.dictionaryEntryID), [unrelated])
        XCTAssertEqual(try self.files().count, 1)
    }

    func testDeletingTheDestinationDuringItsFirstApprovalDoesNotMoveTheSource() async throws {
        defer { try? FileManager.default.removeItem(at: self.directory) }
        let store = PronunciationDictionaryStore(fileURL: self.fileURL)
        let approval = UUID(), destination = UUID()
        try await self.learn(store, evidenceID: approval)
        let before = try self.files()
        do {
            try await self.learn(store,
                evidenceID: approval,
                entryID: destination,
                label: "New",
                replacing: (self.entry, approval)) { _ in
                    try await store.delete(dictionaryEntryID: destination)
                }
            XCTFail("A deleted destination acquired the previous word's recording")
        } catch PronunciationDictionaryStoreError.staleEvidence {}
        let profiles = await self.reloaded()
        XCTAssertEqual(profiles.map(\.dictionaryEntryID), [self.entry])
        XCTAssertEqual(try self.files(), before)
    }
}
