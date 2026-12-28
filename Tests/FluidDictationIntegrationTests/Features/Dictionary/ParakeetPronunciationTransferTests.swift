#if arch(arm64) && DEBUG
import FluidAudio
@testable import FluidVoice_Debug
import Foundation
import PichiGigaAM
import XCTest

@MainActor
final class ParakeetPronunciationTransferTests: XCTestCase {
    private typealias Transfer = ParakeetPronunciationTransfer
    private let entry = SettingsStore.CustomDictionaryEntry(triggers: [], replacement: "OrbitDesk")
    private let target = ParakeetSpeechModelCatalog.v3.pronunciationModelKey

    private func profile(
        model: GigaAMModelDescriptor = GigaAMModelCatalog.coreMLModel, manual: Bool = false, count: Int = 3
    ) -> PronunciationDictionaryProfile {
        let key = GigaAMEncoderDictionaryStorage.modelKey(fingerprint: model.fingerprint)
        let dimension = GigaAMEncoderFeatures.dimension
        let captures = (0..<count).map { _ in
            PronunciationEnrollmentCapture(
                values: [1] + Array(repeating: 0, count: dimension - 1),
                sourceFrameCount: 12,
                modelKey: key,
                observedText: manual ? nil : "orbit disk",
                sourceRecordingID: manual ? nil : UUID(),
                sourceFocalRange: manual ? nil : 31_000..<38_680,
                extractorVersion: GigaAMEncoderFeatures.extractorVersion,
                inspectionID: UUID()
            )
        }
        return .init(dictionaryEntryID: self.entry.id, label: self.entry.replacement, modelKey: key, hiddenSize: dimension, enrollments: captures)
    }

    private func inspection(level: Float, end: Double = 0.64) -> DictionaryAudioInspection {
        let dimension = GigaAMEncoderFeatures.dimension
        var samples = [Float](repeating: 0.9, count: 16_000)
        for index in 2_560..<10_240 { samples[index] = level }
        return .init(
            samples: samples,
            recordedSampleCount: 12_800,
            frames: [.init(offset: 0.16, frameDuration: 0.04, hiddenSize: dimension, values: Array(repeating: 0.5, count: 12 * dimension))],
            words: [.init(text: "neighbor", start: 0, end: 0.15), .init(text: "another", start: 0.65, end: 0.8)],
            selectedStart: 0.16,
            selectedEnd: end
        )
    }

    private func select(_ sources: [PronunciationDictionaryProfile], native: [PronunciationDictionaryProfile] = [], automatic: Bool = true) -> [Transfer] {
        Transfer.select(sources, native: native, target: self.target, labels: [self.entry.id: self.entry.replacement], automaticLearning: automatic)
    }

    func testRequiresIndependentSourcesCurrentLabelAndOptIn() throws {
        var source = self.profile()
        XCTAssertEqual(self.select([source]).count, 1)
        XCTAssertTrue(self.select([source], automatic: false).isEmpty)
        XCTAssertEqual(self.select([self.profile(manual: true)], automatic: false).count, 1)
        source.automaticMatchingEnabled = true
        XCTAssertEqual(self.select([source], automatic: false).count, 1)
        let first = try XCTUnwrap(source.enrollments.first?.sourceRecordingID)
        source.enrollments[2].sourceRecordingID = first
        XCTAssertTrue(self.select([source]).isEmpty)
        XCTAssertTrue(self.select([self.profile(count: 2)]).isEmpty)
        source = self.profile()
        source.label = "Changed"
        XCTAssertTrue(self.select([source]).isEmpty)
        source = self.profile()
        source.enrollments[1].extractorVersion = "different"
        XCTAssertTrue(self.select([source]).isEmpty)
        XCTAssertTrue(Transfer.captures(from: self.profile(), target: "unknown", label: self.entry.replacement, automaticLearning: true).isEmpty)
        XCTAssertFalse(Transfer.supports(GigaAMEncoderDictionaryStorage.modelKey(fingerprint: "unregistered")))
        XCTAssertTrue(Transfer.supports(GigaAMDictionaryAcoustics.modelKey(fingerprint: GigaAMModelCatalog.downloadableModel.fingerprint)))
    }

    func testNativeTripleWinsAndDistinctSourceVariantsNeverMix() throws {
        let source = self.profile()
        let second = self.profile(model: GigaAMModelCatalog.downloadableModel, count: 4)
        let nativeCapture = PronunciationEnrollmentCapture(values: [0, 1], sourceFrameCount: 6, modelKey: self.target, originalAudioID: UUID())
        var native = PronunciationDictionaryProfile(
            dictionaryEntryID: self.entry.id, label: self.entry.replacement, modelKey: self.target, hiddenSize: 2, enrollments: [nativeCapture]
        )
        let selection = self.select([source, second], native: [native])
        XCTAssertEqual(selection.count, 1)
        let plan = try XCTUnwrap(selection.first)
        XCTAssertEqual(plan.source, second)
        XCTAssertEqual(plan.sourceKey, DictionaryNegativeEvidenceResolver.profileKey(second))
        XCTAssertTrue(plan.captures.allSatisfy { $0.modelKey == second.modelKey })
        XCTAssertTrue(DictionaryPronunciationReferences.make(profiles: [second], compatibleModelKey: self.target).isEmpty)
        let oldKey = try XCTUnwrap(self.select([source]).first?.sourceKey)
        XCTAssertEqual(plan.vetoKeys, [oldKey, plan.sourceKey])
        XCTAssertEqual(self.select([second, source]).first?.vetoKeys, plan.vetoKeys)
        XCTAssertEqual(self.select([second]).first?.vetoKeys, [plan.sourceKey])
        let recording = UUID()
        native.enrollments = (0..<3).map { i in
            var sample = nativeCapture
            sample.originalAudioID = UUID()
            sample.sourceRecordingID = recording
            sample.sourceFocalRange = (i * 1_280)..<((i + 1) * 1_280)
            return sample
        }
        XCTAssertFalse(native.hasTemporalRecordings)
        XCTAssertEqual(self.select([source, second], native: [native]).count, 1)
        for i in native.enrollments.indices { native.enrollments[i].sourceRecordingID = UUID() }
        XCTAssertTrue(self.select([source, second], native: [native]).isEmpty)
        var updated = second
        updated.enrollments.removeLast()
        let next = try XCTUnwrap(self.select([updated]).first)
        XCTAssertNotEqual(next.cacheKey, plan.cacheKey)
        XCTAssertNotEqual(next.sourceKey, plan.sourceKey)
    }

    func testWarmSelectionRechecksDonorsConsentAndExactFeedbackBytes() throws {
        let source = self.profile(count: 4)
        let other = self.profile(model: GigaAMModelCatalog.downloadableModel)
        let plan = try XCTUnwrap(self.select([source, other]).first)
        XCTAssertEqual(plan.vetoKeys.count, 2)
        func repeatSelection(_ profile: PronunciationDictionaryProfile, automatic: Bool = true) -> Transfer? {
            Transfer.select(
                [profile], native: [], target: self.target, labels: [self.entry.id: self.entry.replacement],
                automaticLearning: automatic, reusing: [plan.source.id: plan]
            ).first
        }
        let hit = try XCTUnwrap(repeatSelection(source))
        XCTAssertEqual(hit.cacheKey, plan.cacheKey)
        XCTAssertEqual(hit.vetoKeys, [plan.sourceKey])
        XCTAssertNil(repeatSelection(source, automatic: false))
        var mixed = source
        for i in 0..<3 {
            mixed.enrollments[i].sourceRecordingID = nil
            mixed.enrollments[i].sourceFocalRange = nil
            mixed.enrollments[i].observedText = nil
        }
        let full = try XCTUnwrap(self.select([mixed]).first)
        let manual = try XCTUnwrap(Transfer.select(
            [mixed], native: [], target: self.target, labels: [self.entry.id: self.entry.replacement],
            automaticLearning: false, reusing: [mixed.id: full]
        ).first)
        XCTAssertEqual(manual.sourceKey, full.sourceKey)
        XCTAssertEqual(manual.captures.count, 3)
        XCTAssertNotEqual(manual.cacheKey, full.cacheKey)
        var changed = source
        changed.enrollments[0].inspectionID = UUID()
        XCTAssertNotEqual(try XCTUnwrap(repeatSelection(changed)).cacheKey, hit.cacheKey)
        let sample = source.enrollments[0]
        var vector = sample.values
        vector[1] = -Float.zero
        changed.enrollments[0] = .init(
            values: vector, sourceFrameCount: sample.sourceFrameCount, modelKey: sample.modelKey,
            observedText: sample.observedText, sourceRecordingID: sample.sourceRecordingID,
            sourceFocalRange: sample.sourceFocalRange, extractorVersion: sample.extractorVersion, inspectionID: sample.inspectionID
        )
        XCTAssertEqual(changed, source)
        let next = try XCTUnwrap(repeatSelection(changed))
        XCTAssertNotEqual(next.sourceKey, hit.sourceKey)
        XCTAssertEqual(next.sourceKey, DictionaryNegativeEvidenceResolver.profileKey(changed))
    }

    func testWarmFramesBuildOnePrototypeAndRetireItWithTheExactSubset() throws {
        let plan = try XCTUnwrap(self.select([self.profile()]).first)
        let values = [[Float]](repeating: [0, 1], count: 6).flatMap { $0 }
        let frames = Array(repeating: DictionaryMatchFrames(hiddenSize: 2, values: values), count: 3)
        let bytes = frames.count * values.count * MemoryLayout<Float>.size
        var cache = FluidAudioProvider.TemporalReferenceCache(byteLimit: bytes)
        var calls = 0
        func prototype() -> PronunciationEmbedding? {
            calls += 1
            return plan.prototype(frames, hiddenSize: 2)
        }
        XCTAssertTrue(cache.needsWarmup([], transfers: [plan], edges: [:]))
        XCTAssertFalse(cache.insert([], for: plan.cacheKey, prototype: prototype()))
        for _ in 0..<8 {
            XCTAssertTrue(cache.insert(frames, for: plan.cacheKey, prototype: prototype()))
            cache.retain(keys: [plan.cacheKey])
            XCTAssertFalse(cache.needsWarmup([], transfers: [plan], edges: [:]))
            XCTAssertEqual(cache.transferPrototype(for: plan.cacheKey, hiddenSize: 2)?.values, [0, 1])
            XCTAssertNil(cache.transferPrototype(for: plan.cacheKey, hiddenSize: 3))
        }
        XCTAssertFalse(cache.insert(frames, for: "other", prototype: prototype()))
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(cache.byteCount, bytes)
        cache.retain(keys: ["other"])
        XCTAssertNil(cache.transferPrototype(for: plan.cacheKey, hiddenSize: 2))
        XCTAssertTrue(cache.needsWarmup([], transfers: [plan], edges: [:]))
        XCTAssertTrue(cache.insert(frames, for: plan.cacheKey, prototype: prototype()))
        XCTAssertEqual(calls, 2)
        cache.removeAll()
        XCTAssertEqual(cache.byteCount, 0)
        XCTAssertNil(cache.transferPrototype(for: plan.cacheKey, hiddenSize: 2))
    }

    func testWarmTransferDoesNotSuppressMissingNativeEdges() throws {
        let plan = try XCTUnwrap(self.select([self.profile()]).first)
        let native = PronunciationDictionaryProfile(
            dictionaryEntryID: UUID(), label: "Native", modelKey: self.target, hiddenSize: 2,
            enrollments: (0..<3).map { _ in
                .init(values: [1, 0], sourceFrameCount: 1, modelKey: self.target, inspectionID: UUID())
            }
        )
        let key = DictionaryNegativeEvidenceResolver.profileKey(native)
        let values = [[Float]](repeating: [1, 0], count: 6).flatMap { $0 }
        let frames = Array(repeating: DictionaryMatchFrames(hiddenSize: 2, values: values), count: 3)
        var cache = FluidAudioProvider.TemporalReferenceCache()
        XCTAssertTrue(cache.insert(frames, for: plan.cacheKey, prototype: plan.prototype(frames, hiddenSize: 2)))
        XCTAssertTrue(cache.needsWarmup([(native, key)], transfers: [plan], edges: [:]))
        XCTAssertTrue(cache.insert(frames, for: key))
        XCTAssertTrue(cache.needsWarmup([(native, key)], transfers: [plan], edges: [:]))
        let edge = try XCTUnwrap(plan.prototype(frames, hiddenSize: 2))
        let edges = Dictionary(uniqueKeysWithValues: native.enrollments.compactMap(\.inspectionID).map { ($0, edge) })
        XCTAssertFalse(cache.needsWarmup([(native, key)], transfers: [plan], edges: edges))
    }

    func testInspectionUsesOnlyLocalFocalPCMAndRejectsPaddingOrInconsistentCuts() throws {
        var capture = try XCTUnwrap(self.profile().enrollments.first)
        let range = try Transfer.focalRange(self.inspection(level: 0.25), capture: capture)
        XCTAssertEqual(range, 2_560..<10_240)
        XCTAssertThrowsError(try Transfer.focalRange(self.inspection(level: 0.25, end: 0.81), capture: capture))
        capture.sourceFocalRange = 31_000..<38_681
        XCTAssertThrowsError(try Transfer.focalRange(self.inspection(level: 0.25), capture: capture))
    }

    func testIsolatedWordDoesNotAcquireSilentOrUnrecordedContext() throws {
        let capture = try XCTUnwrap(self.profile().enrollments.first)
        let audio = self.inspection(level: 0.25)
        var samples = audio.samples
        for i in 0..<12_800 where !(2_560..<10_240).contains(i) { samples[i] = 0 }
        func input() throws -> (samples: [Float], word: Range<Int>?) {
            let saved = DictionaryAudioInspection(
                samples: samples,
                recordedSampleCount: 12_800,
                frames: audio.frames,
                words: [],
                selectedStart: audio.selectedStart,
                selectedEnd: audio.selectedEnd
            )
            return try Transfer.encoderInput(saved, capture: capture)
        }
        let single = try input()
        XCTAssertNil(single.word)
        XCTAssertEqual(single.samples, Array(repeating: Float(0.25), count: 7_680))
        for i in 10_240..<11_520 { samples[i] = 0.25 }
        let sentence = try input()
        XCTAssertEqual(sentence.word, 2_560..<10_240)
        XCTAssertEqual(sentence.samples, Array(samples.prefix(12_800)))
    }

    func testAdmittedTransferUsesTargetFramesAndLeavesOnlyOriginalsOnDisk() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let previous = PrivateProfileStorage.current, admitted = PrivateProfileStorage.acceptsNewWork
        PrivateProfileStorage.select(try PrivateProfileStorage.proposed(context: nil, generation: UUID(), legacyRootDirectory: folder))
        defer {
            PrivateProfileStorage.select(previous)
            if !admitted { PrivateProfileStorage.closeAdmission() }
        }
        let defaults = PrivateProfileDefaults.shared
        let switches = ["DictionarySharedFeatureMatcherEnabled", "DictionaryNegativeLearningEnabled", "DictionaryNegativeComparisonEnabled"]
        let savedDefaults = PichiDefaultsSnapshot(defaults, keys: switches)
        defer { savedDefaults.restore() }
        for key in switches { defaults.set(true, forKey: key) }
        let url = folder.appendingPathComponent("words.json")
        let store = PronunciationDictionaryStore(fileURL: url, profile: PrivateProfileStorage.current)
        let source = self.profile(manual: true)
        var enrollments = source.enrollments
        for index in enrollments.indices {
            enrollments[index].inspectionID = nil
            enrollments[index].pendingInspection = self.inspection(level: Float(index + 1) / 10)
        }
        try await store.upsert(
            dictionaryEntryID: self.entry.id, label: self.entry.replacement, modelKey: source.modelKey, enrollments: enrollments, automaticMatchingEnabled: true
        )
        let before = try Data(contentsOf: url)
        let lease = UUID(), target = self.target, label = self.entry.replacement
        let read = try store.admitCaptureRead(
            leaseID: lease,
            modelKey: target,
            entryIDs: [self.entry.id],
            includingSharedFamilies: true,
            transfer: { Transfer.captures(from: $0, target: target, label: label, automaticLearning: true) }
        )
        defer { read.close(leaseID: lease) }
        XCTAssertTrue(read.profiles.isEmpty)
        let plan = try XCTUnwrap(Transfer.select(admitted: read, native: [], reusing: [:]).first)
        XCTAssertEqual(plan.cacheKey, self.select(read.transferProfiles).first?.cacheKey)
        let frames = try await plan.frames(store: store, read: read, hiddenSize: 2) { samples in
            XCTAssertEqual(samples.count, 12_800)
            XCTAssertEqual(samples.first, 0.9)
            XCTAssertEqual(samples.last, 0.9)
            let context: [Float] = [1, 0, 1, 0]
            let selected = [[Float]](repeating: [0, 1], count: 6).flatMap { $0 }
            return DictionaryMatchFrames(hiddenSize: 2, values: context + selected + context)
        }
        XCTAssertEqual(frames.count, 3)
        let prototype = try XCTUnwrap(plan.prototype(frames, hiddenSize: 2))
        XCTAssertEqual(prototype.values, [0, 1])
        XCTAssertEqual(prototype.sourceFrameCount, 6)
        XCTAssertNil(plan.prototype(frames, hiddenSize: source.hiddenSize))
        XCTAssertNil(plan.prototype(Array(frames.prefix(2)), hiddenSize: 2))
        let invalid = try await plan.frames(store: store, read: read, hiddenSize: 2) { samples in
            .init(hiddenSize: 2, values: samples[3_000] == 0.2 ? [.nan, 0] : [0, 1])
        }
        XCTAssertTrue(invalid.isEmpty)
        let rejected = try await plan.frames(store: store, read: read, hiddenSize: 2) { samples in
            XCTAssertEqual(samples[3_000], 0.1, "After the first of three fails the remaining two cannot qualify")
            throw PronunciationDictionaryStoreError.inconsistentEnrollment
        }
        XCTAssertTrue(rejected.isEmpty)
        do {
            _ = try await plan.frames(store: store, read: read, hiddenSize: 2) { _ in throw CancellationError() }
            XCTFail("Cancellation cannot be downgraded to an optional miss")
        } catch is CancellationError {}
        read.close(leaseID: lease)
        XCTAssertTrue(Transfer.select(admitted: read, native: [], reusing: [plan.source.id: plan]).isEmpty)
        do {
            _ = try await plan.frames(store: store, read: read, hiddenSize: 2) { _ in
                XCTFail("Closed admission must not fall back to live audio")
                throw CancellationError()
            }
            XCTFail("Closed admission must reject preparation")
        } catch PronunciationDictionaryStoreError.staleEvidence {}
        XCTAssertEqual(try Data(contentsOf: url), before)
        let saved = await store.allProfiles()
        XCTAssertEqual(saved, [plan.source])

        let provider = FluidAudioProvider(
            modelOverride: .parakeetTDT,
            configureWordBoosting: false,
            enhancementOptions: .init(experimentalUnifiedFinalEnabled: false, pronunciationMatchingEnabled: true, customDictionaryEntries: [self.entry]),
            pronunciationStore: store
        )
        provider.modelCacheRootForTesting = folder
        let next = UUID()
        try provider.beginAdmittedTranscription(leaseID: next)
        let routes = try await provider.refreshPronunciationRoutingForTesting(modelKey: target)
        XCTAssertTrue(routes)
        XCTAssertEqual(provider.pronunciationWarmupProfileCount, 1)
        let negatives = DictionaryNegativeExampleStore.shared
        let evidence = DictionaryAcousticEvidence(
            id: UUID(), entryID: self.entry.id, label: label, profileKey: plan.sourceKey, modelKey: source.modelKey, sourceWordRange: 0..<1, frames: frames[0]
        )
        let revision = await negatives.revision()
        try await negatives.save(.init(evidence: evidence, correctedText: "Different", expiresAt: .distantFuture), expectedRevision: revision)
        await provider.endAdmittedTranscription(leaseID: next)
        let blocked = UUID()
        try provider.beginAdmittedTranscription(leaseID: blocked)
        let vetoed = try await provider.refreshPronunciationRoutingForTesting(modelKey: target)
        XCTAssertFalse(vetoed)
        XCTAssertEqual(provider.pronunciationWarmupProfileCount, 0)
        await provider.endAdmittedTranscription(leaseID: blocked)
        try await negatives.clear()
        try await store.delete(dictionaryEntryID: self.entry.id)
        let last = UUID()
        try provider.beginAdmittedTranscription(leaseID: last)
        let deleted = try await provider.refreshPronunciationRoutingForTesting(modelKey: target)
        XCTAssertFalse(deleted)
        XCTAssertEqual(provider.pronunciationWarmupProfileCount, 0)
        await provider.endAdmittedTranscription(leaseID: last)
        await provider.releaseResidency()
    }

    func testOriginalOnlyTransferReadsTheStoredFocalCutWithoutAnInspection() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = PronunciationDictionaryStore(fileURL: folder.appendingPathComponent("words.json"))
        let source = self.profile()
        for var capture in source.enrollments {
            capture.inspectionID = nil
            let evidence = DictionaryLearningAudioEvidence(
                recordingID: UUID(),
                modelKey: source.modelKey,
                observedText: "orbit disk",
                sourceWordRange: 1..<3,
                sourceSampleRange: 28_440..<44_440,
                focalSampleRange: 2_560..<10_240,
                samples: self.inspection(level: 0.2).samples
            )
            let revision = await store.revision(for: self.entry.id)
            try await store.learnOriginalAudio(
                entryID: self.entry.id, label: self.entry.replacement, evidenceID: UUID(), evidence: evidence, capture: capture, expectedRevision: revision
            )
        }
        let all = await store.allProfiles()
        let plan = try XCTUnwrap(self.select(all).first)
        let frames = try await plan.frames(store: store, read: nil, hiddenSize: 2) { samples in
            XCTAssertEqual(samples, Array(repeating: Float(0.2), count: 7_680))
            // Distinct consecutive rows give the temporal matcher an unambiguous alignment.
            return .init(hiddenSize: 2, values: [1, 0, 0, 1, -1, 0])
        }
        XCTAssertEqual(frames.count, 3)
        let query = try XCTUnwrap(frames.first)
        XCTAssertFalse(DictionaryStampMatcher.hits(references: frames, in: query).isEmpty)
        let other = DictionaryMatchFrames(hiddenSize: 2, values: [0, -1, 0, -1, 0, -1])
        XCTAssertTrue(DictionaryStampMatcher.hits(references: frames, in: other).isEmpty)
    }

    func testOnlyTemporalDecisionsReplaceAndKeepTextRulesAndGreyZone() {
        let source = self.profile()
        func replay(_ text: String, score: Float = 0.95, temporal: Bool = true, entries: [SettingsStore.CustomDictionaryEntry] = []) -> String {
            let result = ASRResult(text: text, confidence: 1, duration: 0.48, processingTime: 0, tokenTimings: [
                TokenTiming(token: "▁" + text, tokenId: 1, startTime: 0, endTime: 0.48, confidence: 1)
            ])
            let hit = PronunciationWindowMatch(prototypeIndex: 0, score: score, frameRange: 0..<6)
            return FluidAudioProvider.applyPronunciationMatches(
                result: result,
                matches: [hit],
                profiles: [source],
                labels: [self.entry.id: source.label],
                temporalMatches: temporal ? [.init(prototypeIndex: 0, frameRange: 0..<6)] : [],
                entries: entries
            )
        }
        XCTAssertEqual(replay("OrbitDisk", temporal: false), "OrbitDisk")
        XCTAssertEqual(replay("OrbitDisk"), "OrbitDesk")
        XCTAssertEqual(replay("OrbitDisk", entries: [.init(triggers: ["OrbitDisk"], replacement: "Protected")]), "OrbitDisk")
        XCTAssertEqual(replay("ordinary", score: 0.83), "ordinary")
    }
}
#endif
