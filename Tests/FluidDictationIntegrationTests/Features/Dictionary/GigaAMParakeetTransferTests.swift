@testable import FluidVoice_Debug
import Foundation
import PichiGigaAM
import XCTest

@MainActor
final class GigaAMParakeetTransferTests: XCTestCase {
    private typealias Storage = GigaAMEncoderDictionaryStorage
    private typealias Entry = SettingsStore.CustomDictionaryEntry
    private typealias Capture = PronunciationEnrollmentCapture
    private let sourceKey = ParakeetSpeechModelCatalog.v3.pronunciationModelKey
    private let coreML = Storage.modelKey(fingerprint: GigaAMModelCatalog.coreMLModel.fingerprint)
    private let gguf = Storage.modelKey(fingerprint: GigaAMModelCatalog.downloadableModel.fingerprint)
    private let entry = Entry(triggers: [], replacement: "Alpha")

    private func withStore(_ body: (PronunciationDictionaryStore, URL) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("gigaam-transfer-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let guest = try TemporaryGuestProfile(root: root)
        let profile = guest.profile
        defer {
            guest.restore()
        }
        let store = PronunciationDictionaryStore(fileURL: root.appendingPathComponent("profiles.json"), profile: profile)
        try await body(store, root)
    }

    // The Parakeet vectors have only two dimensions. The test encoder gives the six selected
    // GigaAM frames successive axes, with unrelated context on either side.
    private nonisolated static func features(context: Bool = false, offset: Int = 0) throws -> GigaAMEncoderFeatures {
        let width = GigaAMEncoderFeatures.dimension
        let pad = context ? 2 : 0
        var values = [Float](repeating: 0, count: (6 + 2 * pad) * width)
        for index in 0..<(6 + 2 * pad) {
            let axis = (pad..<(6 + pad)).contains(index) ? index - pad + offset : 99
            values[index * width + axis] = 1
        }
        return try GigaAMEncoderFeatures(values: values)
    }

    private nonisolated static func frames(context: Bool = false, offset: Int = 0) throws -> DictionaryLearningFeatureFrames {
        .init(extractorVersion: GigaAMEncoderFeatures.extractorVersion, frames: .init(
            offset: 0,
            frameDuration: 0.04,
            hiddenSize: GigaAMEncoderFeatures.dimension,
            values: try self.features(context: context, offset: offset).values
        ))
    }

    private func manual(_ level: Float, end: Double = 0.32) -> Capture {
        let samples = [Float](repeating: level, count: 6_400)
        return Capture(
            values: [0, 1],
            sourceFrameCount: 3,
            modelKey: self.sourceKey,
            pendingInspection: DictionaryAudioInspection(
                samples: samples,
                recordedSampleCount: samples.count,
                frames: [.init(offset: 0, frameDuration: 0.08, hiddenSize: 2, values: [Float](repeating: 1, count: 10))],
                words: [],
                selectedStart: 0.08,
                selectedEnd: end
            )
        )
    }

    private func saveManual(_ store: PronunciationDictionaryStore, end: Double = 0.32) async throws {
        let captures = [Float(0.1), 0.2, 0.3].map { self.manual($0, end: end) }
        try await store.upsert(
            dictionaryEntryID: self.entry.id,
            label: self.entry.replacement,
            modelKey: self.sourceKey,
            enrollments: captures,
            automaticMatchingEnabled: true
        )
    }

    private func saveOriginal(
        _ store: PronunciationDictionaryStore, recording: UUID, position: Int = 0, level: Float = 0.25, for word: Entry? = nil
    ) async throws {
        let entry = word ?? self.entry
        let samples = [Float](repeating: -0.5, count: 1_280) + [Float](repeating: level, count: 3_840)
            + [Float](repeating: -0.5, count: 1_280)
        let evidence = DictionaryLearningAudioEvidence(
            recordingID: recording,
            modelKey: self.sourceKey,
            observedText: "Alfa",
            sourceWordRange: 1..<2,
            sourceSampleRange: position..<(position + samples.count),
            focalSampleRange: 1_280..<5_120,
            samples: samples
        )
        let revision = await store.revision(for: entry.id)
        try await store.learnOriginalAudio(
            entryID: entry.id,
            label: entry.replacement,
            evidenceID: UUID(),
            evidence: evidence,
            capture: Capture(
                values: [0, 1],
                sourceFrameCount: 3,
                modelKey: self.sourceKey
            ),
            expectedRevision: revision
        )
    }

    private func saveNative(_ store: PronunciationDictionaryStore, key: String, recordings: [UUID]) async throws {
        let frame = try Self.frames()
        var captures: [Capture] = []
        for id in recordings {
            let enrolled = try await Storage.enrollment(
                samples: [Float](repeating: 0.75, count: 3_840),
                modelKey: key,
                featureFrames: [frame],
                words: [],
                focalRange: 0..<3_840
            )
            var capture = try XCTUnwrap(enrolled)
            capture.sourceRecordingID = id
            capture.sourceFocalRange = 0..<3_840
            capture.observedText = "Alva"
            captures.append(capture)
        }
        try await store.upsert(
            dictionaryEntryID: self.entry.id,
            label: self.entry.replacement,
            modelKey: key,
            enrollments: captures,
            automaticMatchingEnabled: true
        )
    }

    private func snapshot(
        _ store: PronunciationDictionaryStore,
        key: String,
        lease: UUID,
        automatic: Bool = true,
        negatives: DictionaryNegativeExampleStore.CaptureRead? = nil,
        others: [Entry] = []
    ) throws -> GigaAMDictionaryAcoustics.Snapshot {
        let entries = [self.entry] + others
        let selector = Storage.transferSelection(modelKey: key, entries: entries, automaticLearning: automatic)
        let read = try store.admitCaptureRead(
            leaseID: lease,
            modelKey: key,
            entryIDs: Set(entries.map(\.id)),
            fallbackModelKey: Storage.legacyReferenceKey(for: key),
            maximumReferencesPerProfile: 10,
            referenceSelection: { Storage.retainedCaptures($0.enrollments) },
            transfer: selector
        )
        return .init(modelKey: key, generation: "test", enabled: true, entries: entries, pronunciation: read, negatives: negatives)
    }

    func testTransferRequiresCurrentKeysLabelAndConsent() throws {
        let selector = try XCTUnwrap(Storage.transferSelection(modelKey: self.gguf, entries: [self.entry], automaticLearning: false))
        XCTAssertNil(Storage.transferSelection(modelKey: self.coreML + "-other", entries: [self.entry], automaticLearning: true))
        var manual = self.manual(0.2)
        manual.pendingInspection = nil
        manual.inspectionID = UUID()
        var profile = PronunciationDictionaryProfile(
            dictionaryEntryID: self.entry.id,
            label: self.entry.replacement,
            modelKey: self.sourceKey,
            hiddenSize: 2,
            enrollments: [manual],
            automaticMatchingEnabled: false
        )
        XCTAssertTrue(selector(profile).isEmpty)
        profile.automaticMatchingEnabled = true
        XCTAssertEqual(selector(profile), [manual])
        profile.label = "Renamed"
        XCTAssertTrue(selector(profile).isEmpty)
        profile.label = self.entry.replacement
        profile.enrollments[0].extractorVersion = "unregistered"
        XCTAssertTrue(selector(profile).isEmpty)
        let unknown = PronunciationDictionaryProfile(
            dictionaryEntryID: self.entry.id,
            label: self.entry.replacement,
            modelKey: self.sourceKey + "-other",
            hiddenSize: 2,
            enrollments: [manual],
            automaticMatchingEnabled: true
        )
        XCTAssertTrue(selector(unknown).isEmpty)
    }

    func testOneOrTwoNativeCorrectionsNeedDistinctOriginalRecordingsAndNeverBorrowSpelling() async throws {
        for count in 1...2 {
            try await self.withStore { store, _ in
                let repeated = UUID()
                try await self.saveNative(store, key: self.gguf, recordings: Array([repeated, UUID()].prefix(count)))
                try await self.saveOriginal(store, recording: repeated)
                try await self.saveOriginal(store, recording: repeated, position: 9_600)
                let initial = UUID()
                let incomplete = try self.snapshot(store, key: self.gguf, lease: initial)
                defer { incomplete.pronunciation?.close(leaseID: initial) }
                let before = try await Storage.preparedWords(incomplete) { _ in
                    XCTFail("A repeated recording cannot supply another vote")
                    return []
                }
                XCTAssertTrue(before.words.isEmpty)
                for _ in count..<3 { try await self.saveOriginal(store, recording: UUID()) }
                let disabledLease = UUID()
                let disabled = try self.snapshot(store, key: self.gguf, lease: disabledLease, automatic: false)
                defer { disabled.pronunciation?.close(leaseID: disabledLease) }
                XCTAssertTrue(try XCTUnwrap(disabled.pronunciation).transferProfiles.isEmpty)
                let lease = UUID()
                let ready = try self.snapshot(store, key: self.gguf, lease: lease)
                defer { ready.pronunciation?.close(leaseID: lease) }
                XCTAssertNotEqual(Storage.admittedReferenceKey(ready.pronunciation), Storage.admittedReferenceKey(incomplete.pronunciation))
                let donor = try XCTUnwrap(ready.pronunciation?.transferProfiles.first)
                let result = try await Storage.preparedWords(ready) { samples in
                    XCTAssertEqual(samples.count, 3_840)
                    XCTAssertTrue(samples.allSatisfy { $0 == 0.25 })
                    return [try Self.frames()]
                }
                let term = try XCTUnwrap(result.words.first?.term)
                XCTAssertEqual(term.references.count, 3)
                XCTAssertEqual(term.observedVariants, Array(repeating: "Alva", count: count))
                XCTAssertTrue(term.confirmedSpellings.isEmpty)
                XCTAssertEqual(result.feedbackProfileKeys[self.entry.id], Storage.feedbackProfileKey(donor, modelKey: self.gguf))
            }
        }
    }

    func testAnUncalibratedDonorCannotDisableAnExistingWord() throws {
        let features = try Self.features()
        let native = GigaAMEncoderDictionary.Term(
            entryID: UUID(),
            label: "Orbit Desk",
            modelKey: self.gguf,
            references: [features, features, features],
            observedVariants: []
        )
        var donor = GigaAMEncoderDictionary.Term(
            entryID: UUID(),
            label: "Orbit",
            modelKey: self.gguf,
            references: [features, features, features],
            observedVariants: [],
            supplemented: true
        )
        let alone = try GigaAMEncoderDictionary.prepare(terms: [native], modelKey: self.gguf)
        let combined = try GigaAMEncoderDictionary.prepare(terms: [donor, native], modelKey: self.gguf)
        XCTAssertEqual(combined.words.map(\.term.entryID), [native.entryID])
        XCTAssertEqual(combined.words.first?.cohorts.first?.calibration.acceptanceDistance,
                       alone.words.first?.cohorts.first?.calibration.acceptanceDistance)
        XCTAssertTrue(combined.diagnostics.contains { $0.entryID == donor.entryID && $0.reason == .uncalibrated })
        donor.supplemented = false
        XCTAssertTrue(try GigaAMEncoderDictionary.prepare(terms: [native, donor], modelKey: self.gguf).words.isEmpty)
    }

    func testCompleteNativeAndRegisteredFallbackPrecedeTransfer() async throws {
        try await self.withStore { store, _ in
            try await self.saveManual(store)
            try await self.saveNative(store, key: self.gguf, recordings: [UUID(), UUID(), UUID()])
            for key in [self.gguf, self.coreML] {
                let lease = UUID()
                let input = try self.snapshot(store, key: key, lease: lease)
                defer { input.pronunciation?.close(leaseID: lease) }
                let native = try XCTUnwrap(input.pronunciation?.profiles.first)
                let shouldReencode = key == self.coreML
                let result = try await Storage.preparedWords(input) { samples in
                    XCTAssertTrue(shouldReencode)
                    XCTAssertTrue(samples.allSatisfy { $0 == 0.75 })
                    return [try Self.frames()]
                }
                XCTAssertEqual(result.words.first?.term.references.count, 3)
                XCTAssertEqual(result.feedbackProfileKeys[self.entry.id], Storage.feedbackProfileKey(native, modelKey: key))
            }
        }
    }

    func testIncompleteCoreMLUsesRegisteredGGUFBeforeParakeetAndKeepsOneTerm() async throws {
        for (nativeCount, priorCount) in [(1, 2), (2, 1), (1, 3), (3, 3)] {
            try await self.withStore { store, _ in
                try await self.saveManual(store)
                try await self.saveNative(store, key: self.gguf, recordings: (0..<priorCount).map { _ in UUID() })
                try await self.saveNative(store, key: self.coreML, recordings: (0..<nativeCount).map { _ in UUID() })
                let saved = await store.allProfiles()
                let lease = UUID()
                let input = try self.snapshot(store, key: self.coreML, lease: lease)
                defer { input.pronunciation?.close(leaseID: lease) }
                let result = try await Storage.preparedWords(input) { samples in
                    XCTAssertLessThan(nativeCount, 3)
                    XCTAssertEqual(samples, [Float](repeating: 0.75, count: 3_840))
                    return [try Self.frames()]
                }
                XCTAssertEqual(result.words.count, 1)
                let term = try XCTUnwrap(result.words.first?.term)
                XCTAssertEqual(term.references.count, nativeCount == 3 ? 3 : nativeCount + priorCount)
                XCTAssertEqual(term.observedVariants.count, nativeCount)
                XCTAssertTrue(term.confirmedSpellings.isEmpty)
                let expectedKey = nativeCount == 3 ? self.coreML : self.gguf
                let source = try XCTUnwrap(saved.first { $0.modelKey == expectedKey })
                XCTAssertEqual(result.feedbackProfileKeys[self.entry.id], Storage.feedbackProfileKey(source, modelKey: self.coreML))
                let after = await store.allProfiles()
                XCTAssertEqual(after, saved)
            }
        }
    }

    func testRegisteredSupplementRequiresIndependentRecordingsAndPermission() async throws {
        try await self.withStore { store, _ in
            let same = UUID()
            try await self.saveNative(store, key: self.coreML, recordings: [same])
            try await self.saveNative(store, key: self.gguf, recordings: [same, UUID()])
            try await self.saveOriginal(store, recording: UUID())
            for automatic in [true, false] {
                let lease = UUID()
                let input = try self.snapshot(store, key: self.coreML, lease: lease, automatic: automatic)
                defer { input.pronunciation?.close(leaseID: lease) }
                let read = try XCTUnwrap(input.pronunciation)
                XCTAssertEqual(read.transferProfiles.count, automatic ? 2 : 0)
                let result = try await Storage.preparedWords(input) { _ in
                    XCTFail("Do not count a recording twice or combine two partial donor profiles")
                    return []
                }
                XCTAssertTrue(result.words.isEmpty)
            }
            let reverse = UUID()
            let input = try self.snapshot(store, key: self.gguf, lease: reverse)
            defer { input.pronunciation?.close(leaseID: reverse) }
            let read = try XCTUnwrap(input.pronunciation)
            XCTAssertFalse(read.transferProfiles.contains { $0.modelKey == self.coreML })
        }
    }

    func testUnrecordedTailIsNotTransferredAndFailureCanRetry() async throws {
        try await self.withStore { store, _ in
            try await self.saveManual(store, end: 0.44)
            let lease = UUID()
            let input = try self.snapshot(store, key: self.coreML, lease: lease)
            defer { input.pronunciation?.close(leaseID: lease) }
            let result = try await Storage.preparedWords(input) { _ in
                XCTFail("The inspection's padding cannot extend recorded PCM")
                return []
            }
            XCTAssertTrue(result.words.isEmpty)
            XCTAssertFalse(Storage.canCache(result))
        }
    }

    func testMissingNativeFileSkipsOnlyTheOptionalTransfer() async throws {
        try await self.withStore { store, root in
            try await self.saveNative(store, key: self.gguf, recordings: [UUID()])
            try await self.saveManual(store)
            let profiles = await store.profiles(modelKey: self.gguf)
            let id = try XCTUnwrap(profiles.first?.enrollments.first?.inspectionID)
            let file = root.appendingPathComponent("pronunciation-inspection").appendingPathComponent(id.uuidString + ".plist")
            try FileManager.default.removeItem(at: file)
            let lease = UUID()
            let input = try self.snapshot(store, key: self.gguf, lease: lease)
            defer { input.pronunciation?.close(leaseID: lease) }
            let result = try await Storage.preparedWords(input) { _ in
                XCTFail("A broken native baseline must not be replaced by a stale donor")
                return []
            }
            XCTAssertTrue(result.words.isEmpty)
            XCTAssertFalse(Storage.canCache(result))
        }
    }

    func testClosedLeaseAndCancelledEncoderDoNotPublishPartialResults() async throws {
        try await self.withStore { store, _ in
            try await self.saveManual(store)
            let lease = UUID()
            let input = try self.snapshot(store, key: self.coreML, lease: lease)
            defer { input.pronunciation?.close(leaseID: lease) }
            do {
                _ = try await Storage.preparedWords(input) { _ in throw CancellationError() }
                XCTFail("Cancellation was swallowed")
            } catch is CancellationError {}
            do {
                _ = try await Storage.preparedWords(input) { _ in
                    input.pronunciation?.close(leaseID: lease)
                    return [try Self.frames(context: true)]
                }
                XCTFail("A revoked lease produced references")
            } catch PronunciationDictionaryStoreError.staleEvidence {}
        }
    }
}

extension GigaAMParakeetTransferTests {
    private actor DonorEncoder {
        private(set) var levels: [Float] = []

        func encode(_ samples: [Float]) throws -> [DictionaryLearningFeatureFrames] {
            let level = try XCTUnwrap(samples.first)
            self.levels.append(level)
            return [try GigaAMParakeetTransferTests.frames(offset: level == 0.5 ? 12 : 0)]
        }
    }

    func testNewParakeetOutlierDoesNotDisplaceWorkingGGUFTrio() async throws {
        try await self.withStore { store, _ in
            try await self.saveNative(store, key: self.gguf, recordings: [UUID(), UUID()])
            let steps: [(Float, [Float])] = [(0.25, [0.25]), (0.5, [0.5, 0.25]), (0.375, [0.375])]
            var previousKey = ""
            for (level, expectedReads) in steps {
                try await self.saveOriginal(store, recording: UUID(), level: level)
                let lease = UUID()
                let input = try self.snapshot(store, key: self.gguf, lease: lease)
                defer { input.pronunciation?.close(leaseID: lease) }
                let key = Storage.admittedReferenceKey(input.pronunciation)
                XCTAssertNotEqual(key, previousKey)
                previousKey = key
                let donor = try XCTUnwrap(input.pronunciation?.transferProfiles.first)
                let encoder = DonorEncoder()
                let result = try await Storage.preparedWords(input) { try await encoder.encode($0) }
                let reads = await encoder.levels
                XCTAssertEqual(reads, expectedReads)
                let word = try XCTUnwrap(result.words.first)
                XCTAssertEqual(word.cohorts.count, 1)
                let reference = try Self.features()
                XCTAssertEqual(word.cohorts.first?.references, [reference, reference, reference])
                XCTAssertTrue(word.term.needsSpellingSupport)
                XCTAssertEqual(word.term.observedVariants, ["Alva", "Alva"])
                XCTAssertTrue(word.term.confirmedSpellings.isEmpty)
                XCTAssertEqual(result.feedbackProfileKeys[self.entry.id], Storage.feedbackProfileKey(donor, modelKey: self.gguf))
                XCTAssertTrue(Storage.canCache(result))
                XCTAssertTrue(result.diagnostics.isEmpty)
                let source = GigaAMTranscript(
                    text: "Alva",
                    confidence: 0.2,
                    words: [.init(text: "Alva", start: 0, end: 0.24, confidence: 0.2)],
                    endOfUtteranceProbability: nil,
                    processingDuration: 0
                )
                let replay = try await GigaAMEncoderDictionary.correct(
                    transcript: source, features: reference, modelKey: self.gguf, words: result.words, entries: input.entries
                )
                XCTAssertEqual(replay.text, self.entry.replacement)
            }
        }
    }

    func testUnusableParakeetClipCanUseOneIndependentReserveWithoutCachingTheFailure() async throws {
        for key in [self.gguf, self.coreML] {
            try await self.withStore { store, _ in
                try await self.saveNative(store, key: key, recordings: [UUID(), UUID()])
                try await self.saveOriginal(store, recording: UUID(), level: 0.125)
                try await self.saveOriginal(store, recording: UUID(), level: 0.25)
                try await self.saveOriginal(store, recording: UUID(), level: 0.5)
                let lease = UUID()
                let input = try self.snapshot(store, key: key, lease: lease)
                defer { input.pronunciation?.close(leaseID: lease) }
                let encoder = DonorEncoder()
                let result = try await Storage.preparedWords(input) { samples in
                    let frames = try await encoder.encode(samples)
                    return samples.first == 0.5 ? [] : frames
                }
                let reads = await encoder.levels
                XCTAssertEqual(reads, [0.5, 0.25])
                XCTAssertEqual(result.words.map(\.term.entryID), [self.entry.id])
                XCTAssertEqual(result.words.first?.term.references.count, 3)
                XCTAssertEqual(result.words.first?.term.needsSpellingSupport, true)
                XCTAssertEqual(result.words.first?.term.observedVariants, ["Alva", "Alva"])
                XCTAssertEqual(result.feedbackProfileKeys[self.entry.id], Storage.feedbackProfileKey(
                    try XCTUnwrap(input.pronunciation?.transferProfiles.first), modelKey: key
                ))
                XCTAssertFalse(Storage.canCache(result))

                let failed = DonorEncoder()
                let empty = try await Storage.preparedWords(input) { samples in
                    _ = try await failed.encode(samples)
                    return samples.first == 0.125 ? [try Self.frames()] : []
                }
                let attempted = await failed.levels
                XCTAssertEqual(attempted, [0.5, 0.25])
                XCTAssertTrue(empty.words.isEmpty)
                XCTAssertFalse(Storage.canCache(empty))
            }
        }
    }

    func testFailedLastReserveCannotOutliveCancellationOrAClosedLease() async throws {
        try await self.withStore { store, _ in
            try await self.saveNative(store, key: self.gguf, recordings: [UUID(), UUID()])
            try await self.saveOriginal(store, recording: UUID())
            try await self.saveOriginal(store, recording: UUID(), level: 0.5)
            let lease = UUID()
            let input = try self.snapshot(store, key: self.gguf, lease: lease)
            defer { input.pronunciation?.close(leaseID: lease) }
            // The encoder can report its own failure even when a task or profile was closed.
            let cancelled = Task {
                _ = try await Storage.preparedWords(input) { samples in
                    if samples.first == 0.5 { return [] }
                    withUnsafeCurrentTask { $0?.cancel() }
                    throw PronunciationDictionaryStoreError.inconsistentEnrollment
                }
            }
            do {
                try await cancelled.value
                XCTFail("Cancellation must win over a failed reserve")
            } catch is CancellationError {}
            do {
                _ = try await Storage.preparedWords(input) { samples in
                    if samples.first == 0.5 { return [] }
                    input.pronunciation?.close(leaseID: lease)
                    throw PronunciationDictionaryStoreError.inconsistentEnrollment
                }
                XCTFail("A failed reserve must not hide a revoked lease")
            } catch PronunciationDictionaryStoreError.staleEvidence {}
        }
    }

    func testTwoIncompleteTransfersCanFinishOneWordInFourReferenceSlots() async throws {
        try await self.withStore { store, _ in
            let other = Entry(triggers: [], replacement: "Beta")
            for word in [self.entry, other] {
                for level: Float in [0.125, 0.25, 0.25, 0.5] {
                    try await self.saveOriginal(store, recording: UUID(), level: level, for: word)
                }
            }
            let lease = UUID()
            let input = try self.snapshot(store, key: self.gguf, lease: lease, others: [other])
            defer { input.pronunciation?.close(leaseID: lease) }
            let size = try Self.features().values.count * MemoryLayout<Float>.size
            for slots in [1, 2, 3, 4] {
                let encoder = DonorEncoder()
                let result = try await Storage.preparedWords(input, referenceByteLimit: slots * size) { samples in
                    let frames = try await encoder.encode(samples)
                    return samples.first == 0.5 ? [] : frames
                }
                let reads = await encoder.levels
                XCTAssertEqual(reads.filter { $0 == 0.125 }.count, slots < 3 ? 0 : 1)
                XCTAssertEqual(result.words.map(\.term.entryID), slots < 3 ? [] : [self.entry.id])
                XCTAssertTrue(result.diagnostics.contains { $0.reason == .capacityExceeded && $0.entryID == other.id })
                XCTAssertFalse(Storage.canCache(result))
            }
        }
    }

    func testBrokenTransferCannotDisplaceAWritingThatAlreadyCalibrates() async throws {
        try await self.withStore { store, _ in
            let other = Entry(triggers: [], replacement: "Beta")
            try await store.upsert(
                dictionaryEntryID: other.id,
                label: other.replacement,
                modelKey: self.sourceKey,
                enrollments: [Float(0.1), 0.2, 0.3].map { self.manual($0) },
                automaticMatchingEnabled: true
            )
            try await self.saveNative(store, key: self.gguf, recordings: [UUID(), UUID()])
            try await self.saveOriginal(store, recording: UUID())
            try await self.saveOriginal(store, recording: UUID(), level: 0.5)
            let lease = UUID()
            let input = try self.snapshot(store, key: self.gguf, lease: lease, others: [other])
            defer { input.pronunciation?.close(leaseID: lease) }
            // Only the reserve would collide with Beta. It must see Beta as a contrast, never the reverse.
            let prepared = try await Storage.preparedWords(input) { samples in
                samples.first == 0.5 ? [] : [try Self.frames(context: samples.count == 6_400)]
            }
            XCTAssertEqual(prepared.words.map(\.term.entryID), [other.id])
            XCTAssertFalse(Storage.canCache(prepared))
            do {
                _ = try await Storage.preparedWords(input) { samples in
                    if samples.first == 0.25 { throw CancellationError() }
                    return samples.first == 0.5 ? [] : [try Self.frames(context: true)]
                }
                XCTFail("Cancellation during fallback must abort preparation")
            } catch is CancellationError {}
            do {
                _ = try await Storage.preparedWords(input) { samples in
                    if samples.first == 0.25 { input.pronunciation?.close(leaseID: lease) }
                    return samples.first == 0.5 ? [] : [try Self.frames(context: samples.count == 6_400)]
                }
                XCTFail("The reserve outlived the lease")
            } catch PronunciationDictionaryStoreError.staleEvidence {}
        }
    }

    func testRetryCannotReuseEitherRecordingOrScanTheWholeDonor() async throws {
        try await self.withStore { store, _ in
            let native = UUID(), donor = UUID()
            try await self.saveNative(store, key: self.gguf, recordings: [native, UUID()])
            try await self.saveOriginal(store, recording: UUID(), level: 0.125)
            try await self.saveOriginal(store, recording: UUID(), level: 0.5)
            try await self.saveOriginal(store, recording: native)
            try await self.saveOriginal(store, recording: donor)
            try await self.saveOriginal(store, recording: donor, position: 9_600, level: 0.5)
            let lease = UUID()
            let input = try self.snapshot(store, key: self.gguf, lease: lease)
            defer { input.pronunciation?.close(leaseID: lease) }
            let encoder = DonorEncoder()
            let result = try await Storage.preparedWords(input) { try await encoder.encode($0) }
            let reads = await encoder.levels
            XCTAssertEqual(reads, [0.5, 0.5])
            XCTAssertTrue(result.words.isEmpty)
            XCTAssertEqual(result.diagnostics.map(\.reason), [.uncalibrated])
        }
    }

    func testExtraReferenceCannotRecalibrateAnAlreadyWorkingTransfer() async throws {
        try await self.withStore { store, _ in
            let other = Entry(triggers: [], replacement: "Beta")
            try await store.upsert(
                dictionaryEntryID: other.id,
                label: other.replacement,
                modelKey: self.sourceKey,
                enrollments: [Float(0.1), 0.2, 0.3].map { self.manual($0) },
                automaticMatchingEnabled: true
            )
            try await self.saveNative(store, key: self.gguf, recordings: [UUID(), UUID()])
            try await self.saveOriginal(store, recording: UUID())
            try await self.saveOriginal(store, recording: UUID(), level: 0.5)
            let lease = UUID()
            let input = try self.snapshot(store, key: self.gguf, lease: lease, others: [other])
            defer { input.pronunciation?.close(leaseID: lease) }
            // The extra reference is an exact copy of Beta. Feeding it back into
            // Beta's contrasts would invalidate an otherwise calibrated transfer.
            let result = try await Storage.preparedWords(input) { samples in
                let manual = samples.count == 6_400
                return [try Self.frames(context: manual, offset: samples.first == 0.5 ? 12 : 24)]
            }
            XCTAssertEqual(result.words.map(\.term.entryID), [other.id])
            XCTAssertTrue(result.diagnostics.contains { $0.entryID == self.entry.id && $0.reason == .uncalibrated })
            let baseline = try GigaAMAcousticMatcher.calibrateEncoder(
                references: Array(repeating: Self.features(offset: 24), count: 3),
                contrastReferences: [Self.features(), Self.features(), Self.features(offset: 12)]
            )
            let calibration = try XCTUnwrap(result.words.first?.cohorts.first?.calibration)
            XCTAssertEqual(calibration.nearestContrastDistance, baseline?.nearestContrastDistance)
            XCTAssertEqual(calibration.acceptanceDistance, baseline?.acceptanceDistance)

            // Even a competing word that fails its own calibration remains a
            // contrast. Neither transfer may recover by ignoring the other.
            let conflict = try await Storage.preparedWords(input) { samples in
                [try Self.frames(context: samples.count == 6_400, offset: samples.first == 0.5 ? 12 : 0)]
            }
            XCTAssertTrue(conflict.words.isEmpty)
            XCTAssertEqual(conflict.diagnostics.filter { $0.reason == .uncalibrated }.count, 2)
        }
    }

    func testBrokenExtraReferenceIsRetryableAndRevocationOrCancellationAborts() async throws {
        try await self.withStore { store, _ in
            try await self.saveNative(store, key: self.gguf, recordings: [UUID(), UUID()])
            try await self.saveOriginal(store, recording: UUID())
            try await self.saveOriginal(store, recording: UUID(), level: 0.5)
            let lease = UUID()
            let input = try self.snapshot(store, key: self.gguf, lease: lease)
            defer { input.pronunciation?.close(leaseID: lease) }
            let broken = try await Storage.preparedWords(input) { samples in
                samples.first == 0.5 ? [try Self.frames(offset: 12)] : []
            }
            XCTAssertTrue(broken.words.isEmpty)
            XCTAssertFalse(Storage.canCache(broken))
            do {
                _ = try await Storage.preparedWords(input) { samples in
                    if samples.first == 0.25 { throw CancellationError() }
                    return [try Self.frames(offset: 12)]
                }
                XCTFail("Cancellation during the extra encoding was swallowed")
            } catch is CancellationError {}
            do {
                _ = try await Storage.preparedWords(input) { samples in
                    if samples.first == 0.25 { input.pronunciation?.close(leaseID: lease) }
                    return [try Self.frames(offset: samples.first == 0.5 ? 12 : 0)]
                }
                XCTFail("The extra reference outlived its lease")
            } catch PronunciationDictionaryStoreError.staleEvidence {}
        }
    }

    func testMixedSetHonorsBothGigaAMVetoKeys() async throws {
        try await self.withStore { store, root in
            try await self.saveNative(store, key: self.coreML, recordings: [UUID()])
            try await self.saveOriginal(store, recording: UUID())
            try await self.saveOriginal(store, recording: UUID())
            // Both the minimum and the extra donor example match the veto.
            try await self.saveOriginal(store, recording: UUID(), level: 0.5)
            let profiles = await store.allProfiles()
            XCTAssertEqual(profiles.count, 2)
            let file = root.appendingPathComponent("veto.plist")
            let negatives = DictionaryNegativeExampleStore(url: file, profile: PrivateProfileStorage.current)
            for profile in profiles {
                let veto = DictionaryNegativeExampleStore.Example(
                    id: UUID(),
                    entryID: self.entry.id,
                    profileKey: Storage.feedbackProfileKey(profile, modelKey: self.coreML),
                    modelKey: self.coreML,
                    frames: .init(hiddenSize: GigaAMEncoderFeatures.dimension, values: try Self.features().values)
                )
                try PropertyListEncoder().encode([veto]).write(to: file, options: .atomic)
                let lease = UUID()
                let read = try negatives.admitCaptureRead(leaseID: lease, modelKey: self.coreML, entryIDs: [self.entry.id])
                defer { read.close(leaseID: lease) }
                let input = try self.snapshot(store, key: self.coreML, lease: lease, negatives: read)
                defer { input.pronunciation?.close(leaseID: lease) }
                let result = try await Storage.preparedWords(input) { _ in [try Self.frames()] }
                XCTAssertTrue(result.words.isEmpty)
                XCTAssertTrue(result.diagnostics.contains { $0.reason == .uncalibrated })
                let repaired = try await Storage.preparedWords(input) { samples in
                    samples.first == 0.5 ? [] : [try Self.frames()]
                }
                XCTAssertTrue(repaired.words.isEmpty)
                XCTAssertTrue(repaired.diagnostics.contains { $0.reason == .uncalibrated })
                XCTAssertFalse(Storage.canCache(repaired))
            }
        }
    }

    func testPreferredGGUFHonorsCurrentRejectionsFromEveryAdmittedProfile() async throws {
        try await self.withStore { store, root in
            try await self.saveManual(store)
            try await self.saveNative(store, key: self.coreML, recordings: [UUID()])
            try await self.saveNative(store, key: self.gguf, recordings: [UUID(), UUID()])
            let profiles = await store.allProfiles()
            XCTAssertEqual(profiles.count, 3)
            let file = root.appendingPathComponent("negatives.plist")
            let negatives = DictionaryNegativeExampleStore(url: file, profile: PrivateProfileStorage.current)
            for profile in profiles {
                for key in profile.modelKey == self.gguf ? [self.gguf, self.coreML] : [self.coreML] {
                    let veto = DictionaryNegativeExampleStore.Example(
                        id: UUID(),
                        entryID: self.entry.id,
                        profileKey: Storage.feedbackProfileKey(profile, modelKey: key),
                        modelKey: key,
                        frames: .init(hiddenSize: GigaAMEncoderFeatures.dimension, values: try Self.features().values)
                    )
                    try PropertyListEncoder().encode([veto]).write(to: file, options: .atomic)
                    let lease = UUID()
                    let read = try negatives.admitCaptureRead(
                        leaseID: lease,
                        modelKey: self.coreML,
                        entryIDs: [self.entry.id],
                        fallbackModelKey: self.gguf,
                        fallbackEntryIDs: [self.entry.id],
                        transferEntryIDs: [self.entry.id]
                    )
                    defer { read.close(leaseID: lease) }
                    let input = try self.snapshot(store, key: self.coreML, lease: lease, negatives: read)
                    defer { input.pronunciation?.close(leaseID: lease) }
                    let result = try await Storage.preparedWords(input) { _ in [try Self.frames()] }
                    XCTAssertTrue(result.words.isEmpty)
                    XCTAssertTrue(result.diagnostics.contains { $0.reason == (key == self.gguf ? .insufficientReferences : .uncalibrated) })
                }
            }
        }
    }

    func testForeignRejectionPreventsEncodingButDoesNotSuppressNativeTrio() async throws {
        try await self.withStore { store, root in
            try await self.saveManual(store)
            let file = root.appendingPathComponent("foreign.plist")
            let veto = DictionaryNegativeExampleStore.Example(
                id: UUID(),
                entryID: self.entry.id,
                profileKey: "rejected",
                modelKey: self.sourceKey,
                frames: .init(hiddenSize: 2, values: [0, 1])
            )
            try PropertyListEncoder().encode([veto]).write(to: file)
            let negatives = DictionaryNegativeExampleStore(url: file, profile: PrivateProfileStorage.current)
            for native in [false, true] {
                if native { try await self.saveNative(store, key: self.coreML, recordings: [UUID(), UUID(), UUID()]) }
                let lease = UUID()
                let read = try negatives.admitCaptureRead(
                    leaseID: lease,
                    modelKey: self.coreML,
                    entryIDs: [self.entry.id],
                    transferEntryIDs: [self.entry.id]
                )
                defer { read.close(leaseID: lease) }
                let input = try self.snapshot(store, key: self.coreML, lease: lease, negatives: read)
                defer { input.pronunciation?.close(leaseID: lease) }
                let result = try await Storage.preparedWords(input) { _ in
                    XCTFail("A rejected transfer must not run the target encoder")
                    return []
                }
                XCTAssertEqual(result.words.count, native ? 1 : 0)
            }
        }
    }

    #if DEBUG
    private actor Encoder: PichiGigaAMInferenceRuntime {
        var isReady = true
        var executionStatus: GigaAMExecutionStatus? { .init(backend: .cpu) }
        private(set) var transfers = 0
        func load(descriptor: GigaAMModelDescriptor, directory: URL, executionProvider: GigaAMExecutionProvider) {
            XCTFail("The admitted runtime is already loaded")
        }
        func beginAttempt() {}
        func recognizeCompletedWindow(_ samples: [Float], endingAt end: Int, captureEncoderFeatures: Bool,
                                      session: GigaAMWindowReuseSession) throws -> [GigaAMWordTiming] {
            XCTFail("Transfer has no streaming preview")
            throw CancellationError()
        }
        func discardWindowReuse(for sessionID: UUID) {}
        func unload() { self.isReady = false }

        func transcribe(
            _ samples: [Float],
            captureEncoderFeatures: Bool,
            reusingWindowsFor session: GigaAMWindowReuseSession?
        ) throws -> GigaAMTranscript {
            let manual = samples.count == 6_400
            XCTAssertTrue(captureEncoderFeatures)
            if manual {
                XCTAssertNil(session)
                self.transfers += 1
            }
            let confidence: Float = samples.first == 0.95 ? 0.95 : 0.2
            let duration = Double(samples.count) / 16_000
            let features = try GigaAMParakeetTransferTests.features(context: manual, offset: samples.first == 0.7 ? 12 : 0)
            let window = try GigaAMEncoderWindow(offset: 0, ownership: 0..<duration, features: features)
            return GigaAMTranscript(
                text: "Alfa",
                confidence: confidence,
                words: [.init(text: "Alfa", start: 0, end: duration, confidence: confidence)],
                endOfUtteranceProbability: nil,
                processingDuration: 0,
                encoderWindows: [window]
            )
        }
    }

    func testProviderReplaysBothTargetsPreservesFeedbackAndInvalidatesCacheOnUndo() async throws {
        for descriptor in [GigaAMModelCatalog.coreMLModel, GigaAMModelCatalog.downloadableModel] {
            try await self.withStore { store, root in
                let previous = SettingsStore.shared.customDictionaryEntries
                let matcherSetting = "DictionarySharedFeatureMatcherEnabled"
                let priorMatcher = PrivateProfileDefaults.shared.object(forKey: matcherSetting)
                defer {
                    SettingsStore.shared.customDictionaryEntries = previous
                    PrivateProfileDefaults.shared.set(priorMatcher, forKey: matcherSetting)
                }
                SettingsStore.shared.customDictionaryEntries = [self.entry]
                PrivateProfileDefaults.shared.set(true, forKey: matcherSetting)
                let provider = PichiGigaAMProvider(
                    modelStore: .init(directory: root, downloadDescriptor: descriptor),
                    expectedModelFingerprint: descriptor.fingerprint,
                    pronunciationStore: store,
                    compiledModelCacheDirectory: root
                )
                let runtime = Encoder()
                provider.usePreparedRuntimeForTesting(runtime, fingerprint: descriptor.fingerprint)
                let modelKey = Storage.modelKey(fingerprint: descriptor.fingerprint)
                func replay(_ level: Float) async throws -> ASRTranscriptionResult {
                    try await provider.transcribeFinal([Float](repeating: level, count: 3_840))
                }
                do {
                    let before = try await replay(0.5)
                    XCTAssertEqual(before.text, "Alfa")
                    try await self.saveManual(store)
                    let original = await store.allProfiles()
                    let source = try XCTUnwrap(original.first)
                    for index in 0..<2 {
                        let after = try await replay(0.5)
                        XCTAssertEqual(after.text, "Alpha")
                        XCTAssertEqual(provider.lastFinalizationMetrics?.referenceCacheHit, index == 1)
                        let evidence = try XCTUnwrap(after.dictionaryLearningAlignment?.acousticEvidence.first)
                        XCTAssertEqual(evidence.profileKey, DictionaryNegativeEvidenceResolver.profileKey(source) + ":shared-features-v1:" + modelKey)
                        XCTAssertEqual(evidence.modelKey, modelKey)
                        XCTAssertEqual(evidence.frames.values, try Self.features().values)
                        XCTAssertTrue(DictionaryRejectionService.matchesSourceProfile(evidence, in: original))
                    }
                    let unrelated = try await replay(0.7)
                    let confident = try await replay(0.95)
                    XCTAssertEqual(unrelated.text, "Alfa")
                    XCTAssertEqual(confident.text, "Alfa")
                    let persisted = await store.allProfiles()
                    XCTAssertEqual(persisted, original)
                    try await store.removeSavedSample(
                        try XCTUnwrap(source.enrollments.first),
                        dictionaryEntryID: self.entry.id,
                        expectedProfileLabel: self.entry.replacement
                    )
                    let undone = try await replay(0.5)
                    XCTAssertEqual(undone.text, "Alfa")
                    XCTAssertEqual(provider.lastFinalizationMetrics?.referenceCacheHit, false)
                    let transfers = await runtime.transfers
                    XCTAssertEqual(transfers, 3, "Cache hits and incomplete trios must not run the encoder again")
                } catch {
                    await provider.unloadModel()
                    throw error
                }
                await provider.unloadModel()
            }
        }
    }
    #endif
}
