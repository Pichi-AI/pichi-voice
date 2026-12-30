@testable import FluidVoice_Debug
import Foundation
import XCTest

@MainActor
final class DictionaryTransferLeaseTests: XCTestCase {
    private typealias Capture = PronunciationEnrollmentCapture
    private typealias Profile = PronunciationDictionaryProfile

    private func fixture(_ test: (URL, PrivateProfileSnapshot) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let prior = PrivateProfileStorage.current, admitted = PrivateProfileStorage.acceptsNewWork
        let profile = try PrivateProfileStorage.proposed(context: nil, generation: UUID(), legacyRootDirectory: root)
        PrivateProfileStorage.select(profile)
        defer {
            PrivateProfileStorage.select(prior)
            if !admitted { PrivateProfileStorage.closeAdmission() }
            try? FileManager.default.removeItem(at: root)
        }
        try await test(root, profile)
    }

    private func sample(_ model: String, recorded: UUID? = nil) -> Capture {
        Capture(values: [1, 0], sourceFrameCount: 1, modelKey: model, observedText: "laveron",
                sourceRecordingID: recorded, inspectionID: UUID())
    }

    private func makeProfile(_ captures: [Capture], entryID: UUID = UUID(), key: String = "source") -> Profile {
        Profile(dictionaryEntryID: entryID, label: "Laveron", modelKey: key, hiddenSize: 2, enrollments: captures)
    }

    func testIndependentVotesKeepDeliberateTrainingAndTheLastOfRepeatedCorrections() {
        let manual = (0..<4).map { _ in self.sample("source") }
        let repeated = UUID()
        let first = self.sample("source", recorded: repeated)
        var second = first
        second.inspectionID = UUID()
        let third = self.sample("source", recorded: UUID())
        var alias = third
        alias.sourceRecordingID = UUID()
        var invalid = third
        invalid.observedText = nil
        var noAudio = first
        noAudio.inspectionID = nil
        let donor = self.makeProfile(manual + [first, third, second, alias, invalid, noAudio])
        XCTAssertEqual(PronunciationDictionaryStore.transferCaptures(donor), Array(manual.suffix(3)) + [alias, second])
        XCTAssertTrue(PronunciationDictionaryStore.transferCaptures(self.makeProfile(donor.enrollments + [first])).isEmpty)
        XCTAssertTrue(PronunciationDictionaryStore.transferCaptures(self.makeProfile([])).isEmpty)
    }

    func testRepeatedWordUsesOneVoiceVoteAndKeepsTheLatestOccurrence() {
        let id = UUID()
        let first = self.sample("source", recorded: id)
        let last = self.sample("source", recorded: id)
        let other = self.sample("source", recorded: UUID())
        let manual = self.sample("source")
        let one = self.makeProfile([first, first, last])
        XCTAssertEqual(one.matchingEnrollments, [last])
        XCTAssertFalse(one.hasTemporalRecordings)
        XCTAssertEqual(self.makeProfile([manual, other, first, last]).matchingEnrollments, [manual, other, last])
    }

    func testRemovedOriginalCannotDeleteAReapprovedOccurrence() async throws {
        try await self.fixture { root, profile in
            let url = root.appendingPathComponent("words.json")
            let store = PronunciationDictionaryStore(fileURL: url, profile: profile)
            let id = UUID(), sampleID = UUID()
            let evidence = DictionaryLearningAudioEvidence(recordingID: UUID(), modelKey: "source", observedText: "heard",
                sourceWordRange: 0..<1, sourceSampleRange: 0..<3, focalSampleRange: 1..<3, samples: [0, 0.1, 0.3])
            let capture = Capture(values: [1, 0], sourceFrameCount: 1, modelKey: "source")
            func learn() async throws -> Capture {
                try await store.learnOriginalAudio(entryID: id, label: "Laveron", evidenceID: sampleID, evidence: evidence,
                    capture: capture, expectedRevision: store.revision(for: id))
                let saved = await store.allProfiles()
                return try XCTUnwrap(saved.first?.enrollments.first)
            }
            let original = try await learn()
            try await store.removeSavedSample(original, dictionaryEntryID: id, expectedProfileLabel: "Laveron")
            let current = try await learn()
            XCTAssertNotEqual(original, current)
            do {
                try await store.removeSavedSample(original, dictionaryEntryID: id, expectedProfileLabel: "Laveron")
                XCTFail("The removed occurrence cannot own its replacement")
            } catch PronunciationDictionaryStoreError.staleEvidence {}
            let reloaded = PronunciationDictionaryStore(fileURL: url, profile: profile)
            let restored = await reloaded.allProfiles()
            XCTAssertEqual(restored.first?.enrollments, [current])
        }
    }

    /// An observer can open a recording synchronously, while the writer is still in persist().
    /// Keep both the old reader and the one opened at publication alive across a rollback.
    func testReplacingOneApprovalPublishesItsNewAudioAndMetadataTogether() async throws {
        try await self.fixture { root, profile in
            let url = root.appendingPathComponent("profiles.json")
            let store = PronunciationDictionaryStore(fileURL: url, profile: profile)
            let oldEntry = UUID(), nextEntry = UUID(), evidenceID = UUID(), recording = UUID()
            let first = UUID(), second = UUID(), lease = UUID()
            func learn(_ entry: UUID, _ publication: UUID, _ sample: Float, replacing: UUID? = nil) async throws {
                let evidence = DictionaryLearningAudioEvidence(
                    recordingID: recording,
                    modelKey: "source",
                    observedText: "heard",
                    sourceWordRange: 0..<1,
                    sourceSampleRange: 0..<3,
                    focalSampleRange: 1..<3,
                    samples: [0, sample, -sample])
                let saved = try await store.learnOriginalAudio(
                    entryID: entry,
                    label: entry == oldEntry ? "First" : "Second",
                    evidenceID: evidenceID,
                    evidence: evidence,
                    capture: Capture(values: [1, 0], sourceFrameCount: 2, modelKey: "source"),
                    expectedRevision: store.revision(for: entry),
                    publicationID: publication,
                    replacing: replacing.map { ($0, evidenceID) })
                XCTAssertTrue(saved)
            }
            try await learn(oldEntry, first, 0.25)
            await store.commitOriginalAudio(evidenceID: evidenceID, publicationID: first)
            let before = try store.admitCaptureRead(leaseID: lease, modelKey: "source", entryIDs: [oldEntry])
            defer { before.close(leaseID: lease) }
            let original = try XCTUnwrap(before.profiles.first?.enrollments.first)
            let admitted = PublishedAudioRead()
            defer { admitted.value?.close(leaseID: lease) }
            let observer = NotificationCenter.default.addObserver(
                forName: PronunciationDictionaryStore.didChangeNotification,
                object: nil,
                queue: nil
            ) { _ in
                guard let read = try? store.admitCaptureRead(leaseID: lease, modelKey: "source", entryIDs: [nextEntry]) else { return }
                if read.profiles.isEmpty { read.close(leaseID: lease) } else { admitted.set(read) }
            }
            defer { NotificationCenter.default.removeObserver(observer) }
            try await learn(nextEntry, second, 0.75, replacing: oldEntry)
            let atPublication = try XCTUnwrap(admitted.value)
            let next = try XCTUnwrap(atPublication.profiles.first?.enrollments.first)
            XCTAssertEqual(next.originalAudioID, evidenceID)
            XCTAssertEqual(try atPublication.originalAudioSamples(for: next, entryID: nextEntry), [0.75, -0.75])
            XCTAssertEqual(try before.originalAudioSamples(for: original, entryID: oldEntry), [0.25, -0.25])
            let fresh = PronunciationDictionaryStore(fileURL: url, profile: profile)
            let loaded = await fresh.allProfiles()
            let saved = try XCTUnwrap(loaded.first?.enrollments.first)
            XCTAssertEqual(saved, next)
            let audio = try await fresh.originalAudioSamples(for: saved, entryID: nextEntry)
            XCTAssertEqual(audio, [0.75, -0.75])
            try await store.removeOriginalAudio(evidenceID: evidenceID, publicationID: second)
            let restored = try await store.savedAudioSamples(for: original, dictionaryEntryID: oldEntry, expectedProfileLabel: "First")
            XCTAssertEqual(restored, [0.25, -0.25])
            XCTAssertEqual(try atPublication.originalAudioSamples(for: next, entryID: nextEntry), [0.75, -0.75])
        }
    }

    private nonisolated final class PublishedAudioRead: @unchecked Sendable {
        private let lock = NSLock()
        private var read: PronunciationDictionaryStore.CaptureRead?
        var value: PronunciationDictionaryStore.CaptureRead? { self.lock.withLock { self.read } }
        func set(_ read: PronunciationDictionaryStore.CaptureRead) {
            self.lock.withLock { self.read = read }
        }
    }

    func testDonorFilesAreOptionalFrozenAndScopedToTheirLease() async throws {
        try await self.fixture { root, profile in
            let target = self.sample("target", recorded: UUID())
            let donor = self.makeProfile((0..<4).map { _ in self.sample("source", recorded: UUID()) })
            let native = self.makeProfile([target], entryID: donor.dictionaryEntryID, key: "target")
            let excluded = self.makeProfile([self.sample("source")])
            let other = self.makeProfile([self.sample("unsupported")], entryID: donor.dictionaryEntryID, key: "unsupported")
            let store = PronunciationDictionaryStore(fileURL: root.appendingPathComponent("profiles.json"), profile: profile)
            try await store.replaceAllProfiles([donor, excluded, native, other])
            let folder = root.appendingPathComponent("pronunciation-inspection", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let inspection = DictionaryAudioInspection(
                samples: Array(repeating: 0.25, count: 1280),
                recordedSampleCount: 1280,
                frames: [.init(offset: 0, frameDuration: 0.08, hiddenSize: 2, values: [1, 0])],
                words: [],
                selectedStart: 0,
                selectedEnd: 0.08
            )
            let encoder = PropertyListEncoder()
            let bytes = try encoder.encode(inspection)
            func path(_ c: Capture) throws -> URL {
                folder.appendingPathComponent(try XCTUnwrap(c.inspectionID).uuidString + ".plist")
            }
            for c in donor.enrollments.dropFirst() + [target] { try bytes.write(to: path(c)) }
            let lease = UUID()
            let ids: Set<UUID> = [donor.dictionaryEntryID]
            let original = try store.admitCaptureRead(leaseID: lease, modelKey: "target", entryIDs: ids)
            XCTAssertEqual(original.profiles, [native])
            XCTAssertTrue(original.transferProfiles.isEmpty)
            original.close(leaseID: lease)
            let duplicate = try store.admitCaptureRead(leaseID: lease, modelKey: "target", entryIDs: ids, transfer: { $0.enrollments + $0.enrollments })
            XCTAssertTrue(duplicate.transferProfiles.isEmpty)
            duplicate.close(leaseID: lease)
            let read = try store.admitCaptureRead(
                leaseID: lease, modelKey: "target", entryIDs: ids,
                transfer: { $0.modelKey == "source" ? PronunciationDictionaryStore.transferCaptures($0) : [] }
            )
            XCTAssertEqual(read.profiles, [native])
            XCTAssertEqual(read.matchingEnrollments(for: native), [target])
            XCTAssertEqual(read.transferProfiles, [donor])
            XCTAssertEqual(read.matchingEnrollments(for: donor), Array(donor.enrollments.dropFirst().reversed()))
            XCTAssertTrue(read.matchingEnrollments(for: excluded).isEmpty)
            let pinned = donor.enrollments[1]
            try Data("replacement".utf8).write(to: path(pinned), options: .atomic)
            try await store.replaceAllProfiles([native])
            let next = try store.admitCaptureRead(leaseID: UUID(), modelKey: "target", entryIDs: ids,
                                                  transfer: PronunciationDictionaryStore.transferCaptures)
            XCTAssertTrue(next.transferProfiles.isEmpty)
            read.close(leaseID: UUID())
            XCTAssertEqual(try read.inspection(for: XCTUnwrap(pinned.inspectionID)), inspection)
            read.close(leaseID: lease)
            XCTAssertTrue(read.transferProfiles.isEmpty)
            XCTAssertTrue(read.matchingEnrollments(for: donor).isEmpty)
            XCTAssertThrowsError(try read.inspection(for: XCTUnwrap(pinned.inspectionID)))
        }
    }

    func testRejectionSurvivesASwitchWithoutMixingIncompatibleFrames() async throws {
        try await self.fixture { root, profile in
            let store = DictionaryNegativeExampleStore(url: root.appendingPathComponent("veto.plist"), profile: profile, collectionEnabled: { true })
            let entry = UUID(), revision = await store.revision()
            let frames = DictionaryMatchFrames(hiddenSize: 2, values: [1, 0])
            for model in ["source", "target"] {
                let evidence = DictionaryAcousticEvidence(id: UUID(), entryID: entry, label: "Laveron",
                    profileKey: "ref-" + model, modelKey: model, sourceWordRange: 0..<1, frames: frames)
                try await store.save(.init(evidence: evidence, correctedText: "other", expiresAt: .distantFuture), expectedRevision: revision)
            }
            let lease = UUID()
            let normal = try store.admitCaptureRead(leaseID: lease, modelKey: "source", entryIDs: [entry])
            defer { normal.close(leaseID: lease) }
            XCTAssertEqual(normal.frames(entryID: entry, profileKey: "ref-source", modelKey: "source"), [frames])
            XCTAssertFalse(normal.blocksTransfer(for: entry))
            let read = try store.admitCaptureRead(leaseID: lease, modelKey: "source", entryIDs: [entry], transferEntryIDs: [entry])
            XCTAssertTrue(read.blocksTransfer(for: entry))
            XCTAssertFalse(read.blocksTransfer(for: UUID()))
            XCTAssertNotEqual(read.contentFingerprint, normal.contentFingerprint)
            XCTAssertTrue(read.frames(entryID: entry, profileKey: "ref-target", modelKey: "target").isEmpty)
            XCTAssertEqual(read.frames(entryID: entry, profileKey: "ref-source", modelKey: "source"), [frames])
            try await store.clear()
            XCTAssertTrue(read.blocksTransfer(for: entry))
            let next = try store.admitCaptureRead(leaseID: lease, modelKey: "source", entryIDs: [entry], transferEntryIDs: [entry])
            XCTAssertFalse(next.blocksTransfer(for: entry))
            read.close(leaseID: lease)
            next.close(leaseID: lease)
            XCTAssertTrue(next.blocksTransfer(for: entry))
        }
    }
}
