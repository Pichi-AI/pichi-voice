@testable import FluidVoice_Debug
import Foundation
import XCTest

@MainActor
final class PronunciationRollbackTests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let entry = UUID()
    private var fileURL: URL { self.directory.appendingPathComponent("profiles.json") }

    private func learn(_ store: PronunciationDictionaryStore, evidenceID: UUID, publicationID: UUID,
                       entryID: UUID? = nil, label: String = "Probe", replacing: (entryID: UUID, evidenceID: UUID)? = nil,
                       confirm: (@MainActor @Sendable (Bool) async throws -> Void)? = nil) async throws {
        let evidence = DictionaryLearningAudioEvidence(
            recordingID: UUID(),
            modelKey: "synthetic",
            observedText: "heard",
            sourceWordRange: 0..<1,
            sourceSampleRange: 0..<3,
            focalSampleRange: 1..<3,
            samples: [0, 0.2, -0.5]
        )
        var capture = PronunciationEnrollmentCapture(values: [1, 0], sourceFrameCount: 1, modelKey: "synthetic")
        capture.pendingInspection = DictionaryAudioInspection(
            samples: [Float](repeating: 0.25, count: 1280),
            recordedSampleCount: 1280,
            frames: [.init(offset: 0, frameDuration: 0.08, hiddenSize: 2, values: [1, 0])],
            words: [],
            selectedStart: 0,
            selectedEnd: 0.08
        )
        let inserted = try await store.learnOriginalAudio(
            entryID: entryID ?? self.entry,
            label: label,
            evidenceID: evidenceID,
            evidence: evidence,
            capture: capture,
            expectedRevision: store.revision(for: entryID ?? self.entry),
            publicationID: publicationID,
            replacing: replacing,
            confirmPublication: confirm
        )
        XCTAssertTrue(inserted)
    }

    private func fullStore() async throws -> PronunciationDictionaryStore {
        let store = PronunciationDictionaryStore(fileURL: self.fileURL)
        for _ in 0..<10 {
            let evidence = UUID(), publication = UUID()
            try await self.learn(store, evidenceID: evidence, publicationID: publication)
            await store.commitOriginalAudio(evidenceID: evidence, publicationID: publication)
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

    func testFailedProfileWriteAtCapacityKeepsAllFilesAndReleasesNewEvidence() async throws {
        defer { try? FileManager.default.removeItem(at: self.directory) }
        let store = try await self.fullStore()
        let original = await store.allProfiles()
        let before = try self.files()
        let backup = self.directory.appendingPathComponent("original.json")
        try FileManager.default.moveItem(at: self.fileURL, to: backup)
        try FileManager.default.createDirectory(at: self.fileURL, withIntermediateDirectories: false)
        do {
            try await self.learn(store, evidenceID: UUID(), publicationID: UUID())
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

    /// The replaced sample and the one the history limit displaces both come back, with the same ID or another one.
    func testRejectedReplacementRestoresTheOtherWordAtCapacity() async throws {
        defer { try? FileManager.default.removeItem(at: self.directory) }
        let store = try await self.fullStore()
        for keepsID in [false, true] {
            let other = UUID(), old = UUID(), first = UUID()
            try await self.learn(store, evidenceID: old, publicationID: first, entryID: other, label: "Other")
            await store.commitOriginalAudio(evidenceID: old, publicationID: first)
            let original = await store.allProfiles()
            let files = try self.files()
            let next = keepsID ? old : UUID(), publication = UUID()
            try await self.learn(store, evidenceID: next, publicationID: publication, replacing: (other, old))
            let moved = await self.reloaded()
            XCTAssertFalse(moved.contains { $0.dictionaryEntryID == other })
            XCTAssertEqual(moved.first?.enrollments.last?.originalAudioID, next)
            XCTAssertEqual(try self.files().count, files.count - 2)
            try await store.removeOriginalAudio(evidenceID: next, publicationID: publication)
            let cached = await store.allProfiles()
            let reloaded = await self.reloaded()
            XCTAssertEqual(cached, original)
            XCTAssertEqual(reloaded, original)
            XCTAssertEqual(try self.files(), files)
        }
    }

    func testFailedProfileWriteKeepsTheSampleBeingReplaced() async throws {
        defer { try? FileManager.default.removeItem(at: self.directory) }
        let store = PronunciationDictionaryStore(fileURL: self.fileURL)
        let other = UUID(), old = UUID(), first = UUID()
        try await self.learn(store, evidenceID: old, publicationID: first, entryID: other, label: "Other")
        await store.commitOriginalAudio(evidenceID: old, publicationID: first)
        let original = await store.allProfiles()
        let before = try self.files()
        let backup = self.directory.appendingPathComponent("original.json")
        for next in [old, UUID()] {
            try FileManager.default.moveItem(at: self.fileURL, to: backup)
            try FileManager.default.createDirectory(at: self.fileURL, withIntermediateDirectories: false)
            do {
                try await self.learn(store, evidenceID: next, publicationID: UUID(), replacing: (other, old))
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

    func testRollbackRespectsAnEditOfTheReplacedWord() async throws {
        defer { try? FileManager.default.removeItem(at: self.directory) }
        for deletes in [false, true] {
            let store = PronunciationDictionaryStore(fileURL: self.fileURL)
            let other = UUID(), old = UUID(), first = UUID(), publication = UUID()
            try await self.learn(store, evidenceID: old, publicationID: first, entryID: other, label: "Other")
            await store.commitOriginalAudio(evidenceID: old, publicationID: first)
            try await self.learn(store, evidenceID: old, publicationID: publication, replacing: (other, old))
            if deletes {
                try await store.delete(dictionaryEntryID: other)
            } else {
                try await store.updateLabel(dictionaryEntryID: other, label: "Renamed")
            }
            try await store.removeOriginalAudio(evidenceID: old, publicationID: publication)
            let reloaded = await self.reloaded()
            XCTAssertEqual(reloaded.map(\.label), deletes ? [] : ["Renamed"])
            XCTAssertEqual(try self.files().count, deletes ? 1 : 3)
            if !deletes { try await store.delete(dictionaryEntryID: other) }
        }
    }

    func testCancelledPublicationRestoresEveryDisplacedFileAtCapacity() async throws {
        defer { try? FileManager.default.removeItem(at: self.directory) }
        let store = try await self.fullStore()
        let original = await store.allProfiles()
        let files = try self.files()
        XCTAssertEqual(files.count, 21)
        let evidence = UUID(), publication = UUID()
        try await self.learn(store, evidenceID: evidence, publicationID: publication)
        XCTAssertEqual(try self.files().count, 21)
        let inserted = await self.reloaded()
        XCTAssertEqual(inserted.first?.enrollments.last?.originalAudioID, evidence)
        XCTAssertNotEqual(inserted.first?.enrollments.first, original.first?.enrollments.first)
        let rollback = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await store.removeOriginalAudio(evidenceID: evidence, publicationID: publication)
        }
        try await rollback.value
        let reloaded = await self.reloaded()
        XCTAssertEqual(reloaded, original)
        XCTAssertEqual(try self.files(), files)
    }

    func testCommittedPublicationKeepsNewClipAndReleasesDisplacedFiles() async throws {
        defer { try? FileManager.default.removeItem(at: self.directory) }
        let store = try await self.fullStore()
        let evidence = UUID(), publication = UUID()
        try await self.learn(store, evidenceID: evidence, publicationID: publication)
        let inserted = await store.allProfiles()
        await store.commitOriginalAudio(evidenceID: evidence, publicationID: publication)
        try await store.removeOriginalAudio(evidenceID: evidence, publicationID: publication)
        let reloaded = await self.reloaded()
        XCTAssertEqual(reloaded, inserted)
        XCTAssertEqual(reloaded.first?.enrollments.count, 10)
        XCTAssertEqual(reloaded.first?.enrollments.last?.originalAudioID, evidence)
        XCTAssertEqual(try self.files().count, 21)
    }

    func testDeletionAndRelearningSameIDInvalidateOldPublication() async throws {
        defer { try? FileManager.default.removeItem(at: self.directory) }
        let store = try await self.fullStore()
        let evidence = UUID(), old = UUID(), current = UUID()
        try await self.learn(store, evidenceID: evidence, publicationID: old)
        try await store.delete(dictionaryEntryID: self.entry)
        try await store.removeOriginalAudio(evidenceID: evidence, publicationID: old)
        XCTAssertEqual(try self.files().count, 1)
        try await self.learn(store, evidenceID: evidence, publicationID: current)
        await store.commitOriginalAudio(evidenceID: evidence, publicationID: old)
        try await store.removeOriginalAudio(evidenceID: evidence, publicationID: old)
        let reloaded = await self.reloaded()
        XCTAssertEqual(reloaded.first?.enrollments.count, 1)
        XCTAssertEqual(reloaded.first?.enrollments.first?.originalAudioID, evidence)
        try await store.removeOriginalAudio(evidenceID: evidence, publicationID: current)
        let empty = await self.reloaded()
        XCTAssertTrue(empty.isEmpty)
        XCTAssertEqual(try self.files().count, 1)
    }

    func testRollbackSurvivesAnUnrelatedWriteWithoutOverwritingIt() async throws {
        defer { try? FileManager.default.removeItem(at: self.directory) }
        let store = try await self.fullStore()
        let other = UUID(), evidence = UUID(), publication = UUID()
        let before = await store.allProfiles()
        try await self.learn(store, evidenceID: evidence, publicationID: publication)
        let sample = PronunciationEnrollmentCapture(values: [0, 1], sourceFrameCount: 1, modelKey: "synthetic")
        try await store.upsert(dictionaryEntryID: other, label: "Second", modelKey: "synthetic", enrollments: [sample, sample, sample])
        try await store.removeOriginalAudio(evidenceID: evidence, publicationID: publication)
        let profiles = await self.reloaded()
        XCTAssertEqual(profiles.filter { $0.dictionaryEntryID == self.entry }, before)
        XCTAssertEqual(profiles.first { $0.dictionaryEntryID == other }?.label, "Second")
        XCTAssertEqual(try self.files().count, 21)
    }

    func testRollbackKeepsLaterSpellingOfTheWord() async throws {
        defer { try? FileManager.default.removeItem(at: self.directory) }
        let store = try await self.fullStore()
        let evidence = UUID(), publication = UUID()
        var expected = await store.allProfiles()
        expected[0].label = "PROBE"
        try await self.learn(store, evidenceID: evidence, publicationID: publication)
        try await store.updateLabel(dictionaryEntryID: self.entry, label: "PROBE")
        try await store.removeOriginalAudio(evidenceID: evidence, publicationID: publication)
        let actual = await self.reloaded()
        XCTAssertEqual(actual, expected)
        XCTAssertEqual(try self.files().count, 21)
    }

    func testDeletionFromReopenedStoreCannotBeReverted() async throws {
        defer { try? FileManager.default.removeItem(at: self.directory) }
        let store = try await self.fullStore()
        let evidence = UUID(), publication = UUID()
        try await self.learn(store, evidenceID: evidence, publicationID: publication)
        let other = PronunciationDictionaryStore(fileURL: self.fileURL)
        try await other.delete(dictionaryEntryID: self.entry)
        do {
            try await store.removeOriginalAudio(evidenceID: evidence, publicationID: publication)
            XCTFail("A worker with stale metadata must not restore deleted audio")
        } catch PronunciationDictionaryStoreError.staleEvidence {}
        let loaded = await store.allProfiles()
        XCTAssertTrue(loaded.isEmpty)
        XCTAssertEqual(try self.files().count, 1)
    }

    func testRepeatedIDStillPointsToAReadableFileForOlderReadersAndAfterReopening() async throws {
        defer { try? FileManager.default.removeItem(at: self.directory) }
        let store = PronunciationDictionaryStore(fileURL: self.fileURL)
        let first = UUID(), approval = UUID(), published = UUID()
        try await self.learn(store, evidenceID: approval, publicationID: published)
        await store.commitOriginalAudio(evidenceID: approval, publicationID: published)
        let before = try self.files()
        let originalPath = "pronunciation-audio/\(approval.uuidString).json"
        XCTAssertNotNil(before[originalPath])
        let replacement = UUID()
        try await self.learn(store,
            evidenceID: approval,
            publicationID: replacement,
            entryID: first,
            label: "Replacement",
            replacing: (self.entry, approval))
        await store.commitOriginalAudio(evidenceID: approval, publicationID: replacement)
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

    func testFailureToRestoreADisplacedClipKeepsPublishedAudioAndAllowsRetry() async throws {
        defer { try? FileManager.default.removeItem(at: self.directory) }
        let store = PronunciationDictionaryStore(fileURL: self.fileURL)
        let other = UUID(), id = UUID(), initial = UUID(), pending = UUID()
        try await self.learn(store, evidenceID: id, publicationID: initial)
        await store.commitOriginalAudio(evidenceID: id, publicationID: initial)
        let before = try self.files()
        try await self.learn(store,
            evidenceID: id,
            publicationID: pending,
            entryID: other,
            label: "Other",
            replacing: (self.entry, id))
        let active = try self.files()
        let blocker = self.directory.appendingPathComponent("pronunciation-audio/\(id.uuidString).json")
        try FileManager.default.createDirectory(at: blocker, withIntermediateDirectories: false)
        do {
            try await store.removeOriginalAudio(evidenceID: id, publicationID: pending)
            XCTFail("Rollback overwrote an occupied path")
        } catch is CocoaError {}
        XCTAssertEqual(try self.files(), active)
        let reloaded = await self.reloaded()
        let capture = try XCTUnwrap(reloaded.first?.enrollments.first)
        let audio = try await store.savedAudioSamples(for: capture, dictionaryEntryID: other, expectedProfileLabel: "Other")
        XCTAssertEqual(audio, [0.2, -0.5])
        try FileManager.default.removeItem(at: blocker)
        try await store.removeOriginalAudio(evidenceID: id, publicationID: pending)
        XCTAssertEqual(try self.files(), before)
    }

    func testStaleStoreCannotOverwriteNewerAudioForTheSameApproval() async throws {
        defer { try? FileManager.default.removeItem(at: self.directory) }
        let store = PronunciationDictionaryStore(fileURL: self.fileURL)
        let old = UUID(), published = UUID()
        try await self.learn(store, evidenceID: old, publicationID: published)
        await store.commitOriginalAudio(evidenceID: old, publicationID: published)
        let stale = PronunciationDictionaryStore(fileURL: self.fileURL)
        _ = await stale.allProfiles()
        let other = UUID(), pending = UUID()
        try await self.learn(store,
            evidenceID: old,
            publicationID: pending,
            entryID: other,
            label: "New",
            replacing: (self.entry, old))
        await store.commitOriginalAudio(evidenceID: old, publicationID: pending)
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
        let id = UUID(), publication = UUID()
        try await self.learn(other, evidenceID: id, publicationID: publication)
        await other.commitOriginalAudio(evidenceID: id, publicationID: publication)
        let before = try self.files()
        do {
            try await self.learn(stale, evidenceID: id, publicationID: UUID(), entryID: UUID())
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
            try await self.learn(store, evidenceID: UUID(), publicationID: UUID())
            XCTFail("An unsupported file was replaced with an empty v1 dictionary")
        } catch let error as CocoaError { XCTAssertEqual(error.code, .fileReadCorruptFile) }
        XCTAssertEqual(try self.files(), before)
    }

    func testApprovingAnotherWordKeepsAnUnrelatedDeletionMadeDuringTheDecision() async throws {
        defer { try? FileManager.default.removeItem(at: self.directory) }
        let store = PronunciationDictionaryStore(fileURL: self.fileURL)
        let original = UUID(), first = UUID()
        try await self.learn(store, evidenceID: original, publicationID: first)
        await store.commitOriginalAudio(evidenceID: original, publicationID: first)
        let old = await store.allProfiles()
        let clip = try XCTUnwrap(old.first?.enrollments.first)
        let next = UUID(), newID = UUID()
        let oldEntry = self.entry
        try await self.learn(store, evidenceID: newID, publicationID: UUID(), entryID: next) { _ in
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
        let first = UUID(), next = UUID(), unrelated = UUID(), id = UUID()
        try await self.learn(store, evidenceID: id, publicationID: first)
        await store.commitOriginalAudio(evidenceID: id, publicationID: first)
        let previous = self.entry
        let manual = PronunciationEnrollmentCapture(values: [1, 0], sourceFrameCount: 1, modelKey: "synthetic")
        try await self.learn(store,
            evidenceID: id,
            publicationID: UUID(),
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
            try await self.learn(store, evidenceID: id, publicationID: UUID(), replacing: (next, id)) { _ in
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
        let approval = UUID(), accepted = UUID(), destination = UUID()
        try await self.learn(store, evidenceID: approval, publicationID: accepted)
        await store.commitOriginalAudio(evidenceID: approval, publicationID: accepted)
        let before = try self.files()
        do {
            try await self.learn(store,
                evidenceID: approval,
                publicationID: UUID(),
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

    func testProfileRetirementRejectsPendingRollback() async throws {
        defer { try? FileManager.default.removeItem(at: self.directory) }
        let store = try await self.fullStore()
        let evidence = UUID(), publication = UUID()
        try await self.learn(store, evidenceID: evidence, publicationID: publication)
        let files = try self.files()
        await store.prepareForProfileTransition()
        do {
            try await store.removeOriginalAudio(evidenceID: evidence, publicationID: publication)
            XCTFail("Retired stores must not write to the old profile")
        } catch PronunciationDictionaryStoreError.staleEvidence {}
        XCTAssertEqual(try self.files(), files)
    }
}
