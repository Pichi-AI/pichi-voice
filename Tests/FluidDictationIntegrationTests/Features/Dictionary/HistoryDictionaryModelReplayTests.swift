@testable import FluidVoice_Debug
import Foundation
import XCTest

#if DEBUG
@MainActor
final class HistoryDictionaryModelReplayTests: XCTestCase {
    private typealias Receipt = DictionaryAudioLearningService.SavedCorrection
    private let entry = SettingsStore.CustomDictionaryEntry(triggers: ["synthetik"], replacement: "Synthetic")
    private let recording = UUID()
    private let request = UUID()
    private var warmed: [String] = []
    private var store: PronunciationDictionaryStore!
    private var worker: DictionaryAudioLearningService!

    override func setUp() async throws {
        try await super.setUp()
        let guest = try PichiMeetingGuestProfile()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let settings = SettingsStore(defaults: try XCTUnwrap(CorrectionMemoryDefaults(suiteName: nil)), initializeDesktop: false)
        settings.customDictionaryEntries = [self.entry]
        self.store = PronunciationDictionaryStore(fileURL: directory.appendingPathComponent("profiles.json"))
        self.worker = DictionaryAudioLearningService(
            store: self.store,
            settings: settings,
            prepareSavedPronunciations: { [weak self] key in self?.warmed.append(key) },
            extract: { .init(values: [1, 0], sourceFrameCount: 4, modelKey: $0.modelKey) },
            canProcess: { true },
            canProcessHistory: { true },
            isCurrent: { settings.customDictionaryEntries.contains($0) }
        )
        addTeardownBlock { @MainActor [self] in
            await self.worker.prepareForPrivateProfileTransition()
            guest.restore()
            if FileManager.default.fileExists(atPath: directory.path) { try FileManager.default.removeItem(at: directory) }
        }
    }

    private func evidence(_ key: String) -> DictionaryLearningAudioEvidence {
        .init(
            recordingID: self.recording,
            modelKey: key,
            observedText: "synthetik",
            sourceWordRange: 0..<1,
            sourceSampleRange: 0..<3,
            focalSampleRange: 1..<3,
            samples: [0, 0.25, -0.25]
        )
    }

    private func save(_ key: String, history: Bool = true, publishing: DictionaryAudioLearningService.TargetPublication = .unchanged) async throws -> Receipt? {
        let completed = expectation(description: "History approval resolved")
        let evidence = self.evidence(key)
        var receipt: Receipt?
        let accepted = self.worker.enqueue(
            entry: self.entry,
            evidenceID: self.request,
            explicitHistory: history,
            isValid: { true },
            publishTarget: { publishing },
            didPersist: { receipt = $0; completed.fulfill() },
            didFail: { completed.fulfill() },
            prepare: { evidence }
        )
        XCTAssertTrue(accepted)
        await fulfillment(of: [completed], timeout: 3)
        return receipt
    }

    func testOneHistoryApprovalCanTrainTwoModelsWithoutTransferringUndo() async throws {
        let firstResult = try await self.save("synthetic-gigaam")
        let first = try XCTUnwrap(firstResult)
        let secondResult = try await self.save("parakeet-v3")
        let second = try XCTUnwrap(secondResult)
        XCTAssertNotEqual(first.id, second.id)
        XCTAssertEqual(first.historyRequestID, self.request)
        XCTAssertEqual(second.historyRequestID, self.request)
        let duplicateResult = try await self.save("parakeet-v3")
        let duplicate = try XCTUnwrap(duplicateResult)
        XCTAssertTrue(duplicate.wasAlreadyPresent)
        XCTAssertEqual(duplicate.id, second.id)
        XCTAssertEqual(self.warmed, ["synthetic-gigaam", "parakeet-v3"])
        let didUndoDuplicate = try await self.worker.undoSavedCorrection(duplicate)
        XCTAssertFalse(didUndoDuplicate)
        let before = await self.store.allProfiles()
        XCTAssertEqual(Set(before.flatMap(\.enrollments).compactMap(\.originalAudioID)), [first.id, second.id])
        let didUndo = try await self.worker.undoSavedCorrection(second)
        XCTAssertTrue(didUndo)
        let after = await self.store.allProfiles()
        XCTAssertEqual(after.map(\.modelKey), ["synthetic-gigaam"])
        let remaining = try XCTUnwrap(after.first?.enrollments.first)
        let audio = try await self.store.originalAudioSamples(for: remaining, entryID: self.entry.id)
        XCTAssertEqual(audio, [0.25, -0.25])
        XCTAssertEqual(self.worker.dictionaryEntries, [self.entry])
    }

    func testOlderAudioSurvivesModelSwitchRejectedPublicationAndSuccessfulRetry() async throws {
        let original = self.evidence("synthetic-gigaam")
        let revision = await self.store.revision(for: self.entry.id)
        let inserted = try await self.store.learnOriginalAudio(
            entryID: self.entry.id,
            label: self.entry.replacement,
            evidenceID: self.request,
            evidence: original,
            capture: .init(values: [1, 0], sourceFrameCount: 4, modelKey: original.modelKey),
            expectedRevision: revision
        )
        XCTAssertTrue(inserted)
        let duplicate = try await self.save(original.modelKey)
        XCTAssertTrue(try XCTUnwrap(duplicate).wasAlreadyPresent)
        let rejected = try await self.save("parakeet-v3", publishing: .rejected)
        XCTAssertNil(rejected)
        XCTAssertTrue(self.warmed.isEmpty)
        let before = await self.store.allProfiles()
        XCTAssertEqual(before.flatMap(\.enrollments).compactMap(\.originalAudioID), [self.request])
        let accepted = try await self.save("parakeet-v3")
        XCTAssertFalse(try XCTUnwrap(accepted).wasAlreadyPresent)
        XCTAssertEqual(self.warmed, ["parakeet-v3"])
        let after = await self.store.allProfiles()
        XCTAssertEqual(after.first(where: { $0.modelKey == original.modelKey }), before.first)
        XCTAssertEqual(after.count, 2)
    }

    func testUndoCancelsAPendingRepeatOfTheSameHistoryApproval() async throws {
        let result = try await self.save("parakeet-v3")
        let saved = try XCTUnwrap(result)
        await self.worker.pauseForForegroundAdmission()
        let evidence = self.evidence("parakeet-v3")
        XCTAssertTrue(self.worker.enqueue(
            entry: self.entry,
            evidenceID: self.request,
            isValid: { true },
            prepare: { XCTFail("A revoked replay was prepared"); return evidence }
        ))
        let undone = try await self.worker.undoSavedCorrection(saved)
        XCTAssertTrue(undone)
        XCTAssertEqual(self.worker.pendingCount, 0)
        self.worker.resumeAfterForegroundAdmission()
        XCTAssertEqual(self.warmed, ["parakeet-v3"])
    }

    func testAutomaticApprovalKeepsItsIdentityAndStaleWorkCannotWarm() async throws {
        let completed = expectation(description: "Stale approval retired")
        let evidence = self.evidence("parakeet-v3")
        var valid = true
        let queued = self.worker.enqueue(
            entry: self.entry,
            evidenceID: self.request,
            explicitHistory: false,
            isValid: { true },
            isCurrentBeforePreparation: { true },
            publishTarget: { valid ? .unchanged : .rejected },
            didPersist: { _ in XCTFail("Rejected approval was published") },
            didFail: { completed.fulfill() },
            prepare: { valid = false; return evidence }
        )
        XCTAssertTrue(queued)
        await fulfillment(of: [completed], timeout: 3)
        XCTAssertTrue(self.warmed.isEmpty)
        let result = try await self.save("parakeet-v3", history: false)
        let saved = try XCTUnwrap(result)
        XCTAssertEqual(saved.id, self.request)
        XCTAssertNil(saved.historyRequestID)
        XCTAssertEqual(self.warmed, ["parakeet-v3"])
        let undone = try await self.worker.undoSavedCorrection(saved)
        XCTAssertTrue(undone)
        let remaining = await self.store.allProfiles()
        XCTAssertTrue(remaining.isEmpty)
    }
}
#endif
