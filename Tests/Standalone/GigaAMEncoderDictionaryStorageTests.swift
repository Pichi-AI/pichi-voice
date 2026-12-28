#if GIGAAM_ENCODER_STORAGE_STANDALONE
import Foundation
import PichiGigaAM

// Storage neighbors are in-memory, observable and have no global store or model API.
// The bridge, feature values, calibration, preparation and projected pure policies are production code.
nonisolated enum SettingsStore {
    struct CustomDictionaryEntry: Sendable { let id: UUID; let triggers: [String]; let replacement: String }
}
nonisolated struct ASRWordTiming: Sendable { let text: String; let start: Double; let end: Double }
nonisolated struct DictionaryAcousticEvidence: Sendable {}
nonisolated struct DictionaryMatchFrames: Sendable {
    let hiddenSize: Int; let values: [Float]
    var count: Int { values.count / max(1, hiddenSize) }
}
nonisolated enum DictionaryMatchPlaygroundError: Error { case unavailable(String) }
nonisolated enum DictionaryMatcherExperiment { static let version = "synthetic-encoder-storage-test" }
nonisolated enum DictionaryLexicalEvidence {
    static func hasRequiredLexicons(_ languages: [String]) -> Bool { preconditionFailure("Storage preparation must not query lexicons") }
    static func isUnknownTerm(_ text: String, requiredLanguages: [String]) -> Bool { preconditionFailure("Storage preparation must not query lexicons") }
}

nonisolated enum ParakeetSpeechModelCatalog {
    static func descriptor(forPronunciationModelKey key: String) -> String? { key == "parakeet-v3" ? key : nil }
}

actor PronunciationDictionaryStore {
    nonisolated static func transferCaptures(_ profile: PronunciationDictionaryProfile) -> [PronunciationEnrollmentCapture] {
        profile.enrollments
    }
    private let inspections: [UUID: DictionaryAudioInspection]
    private(set) var reads = 0
    init(inspections: [UUID: DictionaryAudioInspection] = [:]) { self.inspections = inspections }
    func inspection(for id: UUID) throws -> DictionaryAudioInspection {
        reads += 1
        guard let result = inspections[id] else { throw PronunciationDictionaryStoreError.staleEvidence }
        return result
    }
    // ACTUAL_MATCHING_ENROLLMENTS
    nonisolated final class CaptureRead: @unchecked Sendable {
        private var open = true
        var isOpen: Bool { lock.withLock { open } }
        func close() { lock.withLock { open = false } }
        let profiles: [PronunciationDictionaryProfile]
        let transferProfiles: [PronunciationDictionaryProfile]
        func originalAudioSamples(for capture: PronunciationEnrollmentCapture, entryID: UUID) throws -> [Float] {
            throw PronunciationDictionaryStoreError.staleEvidence
        }
        private let pinned: [String: [PronunciationEnrollmentCapture]]
        private let inspections: [UUID: DictionaryAudioInspection]
        private let lock = NSLock()
        private var reads = 0
        var readCount: Int { lock.withLock { reads } }
        init(profiles: [PronunciationDictionaryProfile], inspections: [UUID: DictionaryAudioInspection],
             transferProfiles: [PronunciationDictionaryProfile] = [],
             pinned: [String: [PronunciationEnrollmentCapture]]? = nil) {
            self.profiles = profiles; self.inspections = inspections
            self.transferProfiles = transferProfiles
            self.pinned = pinned ?? Dictionary(uniqueKeysWithValues: (profiles + transferProfiles).map {
                ($0.id, GigaAMEncoderDictionaryStorage.retainedCaptures($0.enrollments))
            })
        }
        func matchingEnrollments(for profile: PronunciationDictionaryProfile) -> [PronunciationEnrollmentCapture] { pinned[profile.id] ?? [] }
        func optionalInspection(for id: UUID) throws -> DictionaryAudioInspection? {
            lock.withLock { reads += 1; return inspections[id] }
        }
        func inspection(for id: UUID) throws -> DictionaryAudioInspection {
            try lock.withLock {
                reads += 1
                guard let value = inspections[id] else { throw PronunciationDictionaryStoreError.staleEvidence }
                return value
            }
        }
    }
}
nonisolated enum DictionaryNegativeExampleStore {
    final class CaptureRead: @unchecked Sendable {
        let isOpen = true
        func blocksTransfer(for entryID: UUID) -> Bool { false }
        let entryID: UUID; let profileKey: String; let modelKey: String; let values: [DictionaryMatchFrames]
        init(entryID: UUID, profileKey: String, modelKey: String, values: [DictionaryMatchFrames]) {
            self.entryID = entryID; self.profileKey = profileKey; self.modelKey = modelKey; self.values = values
        }
        func frames(entryID: UUID, profileKey: String, modelKey: String) -> [DictionaryMatchFrames] {
            entryID == self.entryID && profileKey == self.profileKey && modelKey == self.modelKey ? values : []
        }
    }
}

@main @MainActor struct GigaAMEncoderDictionaryStorageTests {
    static var checks = 0
    static func expect(_ value: Bool, _ message: String) {
        checks += 1
        if !value { FileHandle.standardError.write(Data(("FAILED: " + message + "\n").utf8)) }
        precondition(value, message)
    }
    static func window(offset: Double = 0, first: Int = 0, count: Int = 25,
                       recipe: String = GigaAMEncoderFeatures.extractorVersion) -> DictionaryLearningFeatureFrames {
        var values = [Float](repeating: 0, count: count * 768)
        for i in 0..<count { values[i * 768 + (first + i) % 768] = 1 }
        return .init(extractorVersion: recipe, frames: .init(offset: offset, frameDuration: 0.04, hiddenSize: 768, values: values))
    }
    private static func checkMigration(_ saved: [PronunciationEnrollmentCapture], inspections: [UUID: DictionaryAudioInspection],
                                       entry: UUID, pcm: [Float]) async throws {
        let active = GigaAMEncoderDictionaryStorage.modelKey(fingerprint: GigaAMModelCatalog.coreMLModel.fingerprint)
        let legacy = GigaAMEncoderDictionaryStorage.modelKey(fingerprint: GigaAMModelCatalog.downloadableModel.fingerprint)
        expect(GigaAMEncoderDictionaryStorage.legacyReferenceKey(for: active) == legacy &&
               GigaAMEncoderDictionaryStorage.legacyReferenceKey(for: active + "-changed") == nil &&
               GigaAMEncoderDictionaryStorage.legacyReferenceKey(for: legacy) == nil, "Only the pinned upgrade direction admits migration")
        let old = saved.map { value in
            PronunciationEnrollmentCapture(values: value.values, sourceFrameCount: value.sourceFrameCount, modelKey: legacy,
                originalAudioID: value.originalAudioID, observedText: value.observedText, sourceRecordingID: value.sourceRecordingID,
                extractorVersion: value.extractorVersion, capturedAt: value.capturedAt, inspectionID: value.inspectionID)
        }
        let profile = PronunciationDictionaryProfile(dictionaryEntryID: entry, label: "Alpha", modelKey: legacy, hiddenSize: 768, enrollments: old)
        let read = PronunciationDictionaryStore.CaptureRead(profiles: [profile], inspections: inspections)
        let entries = [SettingsStore.CustomDictionaryEntry(id: entry, triggers: [], replacement: "Alpha")]
        let snapshot = GigaAMDictionaryAcoustics.Snapshot(modelKey: active, generation: "test", enabled: true,
            entries: entries, pronunciation: read, negatives: nil)
        let unavailable = try await GigaAMEncoderDictionaryStorage.preparedWords(snapshot)
        expect(unavailable.words.isEmpty, "Old vectors never silently substitute for Core ML references")
        let newWindow = window(first: 300)
        let reencode: GigaAMEncoderDictionaryStorage.Reencode = { samples in
            guard samples == pcm else { throw PronunciationDictionaryStoreError.inconsistentEnrollment }
            return [newWindow]
        }
        let migrated = try await GigaAMEncoderDictionaryStorage.preparedWords(snapshot, reencode: reencode)
        let term = migrated.words.first?.term
        expect(term?.modelKey == active && term?.references.count == old.count && read.readCount == old.count,
               "New features are derived individually from every admitted original recording")
        // Original selected interval 0.61...0.77 s selects frames 15...19 of the new recording.
        expect(term?.references.allSatisfy { $0.frameCount == 5 && $0.values[315] == 1 } == true,
               "Re-extraction crops the original focal interval in the new feature space")
        expect(profile.modelKey == legacy && profile.enrollments == old, "Persisted legacy provenance and original records stay intact")
        // Preserve a complete fallback despite one new, different Core ML reference.
        let native = PronunciationEnrollmentCapture(
            values: saved[0].values,
            sourceFrameCount: saved[0].sourceFrameCount,
            modelKey: active,
            extractorVersion: saved[0].extractorVersion,
            inspectionID: saved[0].inspectionID
        )
        let partial = PronunciationDictionaryProfile(dictionaryEntryID: entry, label: "Alpha", modelKey: active, hiddenSize: 768, enrollments: [native])
        var fallback = profile
        fallback.automaticMatchingEnabled = true
        fallback.enrollments.removeFirst()
        fallback.enrollments[2].sourceFocalRange = 9_760..<12_320
        let admit = GigaAMEncoderDictionaryStorage.transferSelection(modelKey: active, entries: entries, automaticLearning: true)
        expect(admit?(fallback) == fallback.enrollments, "An incomplete native set can admit the registered GGUF recordings")
        let combined = PronunciationDictionaryStore.CaptureRead(profiles: [partial], inspections: inspections, transferProfiles: [fallback])
        let mixedInput = GigaAMDictionaryAcoustics.Snapshot(modelKey: active, generation: "test", enabled: true, entries: entries, pronunciation: combined, negatives: nil)
        let mixed = try await GigaAMEncoderDictionaryStorage.preparedWords(mixedInput, reencode: reencode)
        expect(mixed.words.count == 1 && mixed.words.first?.term.references.count == 4,
               "One outlying native reference cannot hide the complete compatible trio")
        expect(mixed.feedbackProfileKeys[entry] == GigaAMEncoderDictionaryStorage.feedbackProfileKey(fallback, modelKey: active),
               "Mixed decisions preserve the admitted GGUF identity and the target Core ML key")
        let boundaryInspection = DictionaryAudioInspection(
            samples: pcm,
            recordedSampleCount: pcm.count,
            frames: [newWindow.frames],
            words: [],
            selectedStart: Double(2_002) / 16_000,
            selectedEnd: Double(5_120) / 16_000
        )
        for index in fallback.enrollments.indices {
            fallback.enrollments[index].sourceRecordingID = UUID()
            fallback.enrollments[index].sourceFocalRange = 2_002..<5_120
        }
        let boundary = PronunciationDictionaryStore.CaptureRead(profiles: [], inspections: inspections.mapValues { _ in boundaryInspection }, transferProfiles: [fallback])
        let restoredInput = GigaAMDictionaryAcoustics.Snapshot(modelKey: active, generation: "test", enabled: true, entries: entries, pronunciation: boundary, negatives: nil)
        let restored = try await GigaAMEncoderDictionaryStorage.preparedWords(restoredInput, reencode: reencode)
        expect(restored.words.first?.term.references.first?.frameCount == 5, "A sample number stored as seconds keeps its exact width")
        // The same pinned PCM can come from a different encoder. Its old vectors and
        // spellings must not be used, even if this is the only profile for the word.
        let samples = saved.prefix(3).map {
            PronunciationEnrollmentCapture(values: [1, 0], sourceFrameCount: 2, modelKey: "parakeet-v3", observedText: "donor", inspectionID: $0.inspectionID)
        }
        let donor = PronunciationDictionaryProfile(dictionaryEntryID: entry, label: "Alpha", modelKey: "parakeet-v3", hiddenSize: 2, enrollments: samples, automaticMatchingEnabled: true)
        for target in [active, legacy] {
            let selection = GigaAMEncoderDictionaryStorage.transferSelection(modelKey: target, entries: entries, automaticLearning: false)
            expect(selection?(donor) == samples, "Explicit manual PCM is eligible for the pinned GigaAM target")
            let transfer = PronunciationDictionaryStore.CaptureRead(profiles: [], inspections: inspections, transferProfiles: [donor])
            let frozen = GigaAMDictionaryAcoustics.Snapshot(modelKey: target, generation: "test", enabled: true, entries: entries, pronunciation: transfer, negatives: nil)
            let prepared = try await GigaAMEncoderDictionaryStorage.preparedWords(frozen, reencode: reencode)
            let transferred = prepared.words.first?.term
            expect(transferred?.modelKey == target && transferred?.references == Array(term?.references.prefix(3) ?? []),
                   "Both targets re-encode the exact cut identically to an equivalent legacy GigaAM recording")
            expect(transferred?.observedVariants.isEmpty == true && transferred?.confirmedSpellings.isEmpty == true,
                   "A donor spelling is not a target ASR observation")
            expect(prepared.feedbackProfileKeys[entry] == DictionaryNegativeEvidenceResolver.profileKey(donor) + ":shared-features-v1:" + target,
                   "A transferred decision identifies its original donor and target")
            func replay(_ firstAxis: Int, confidence: Float = 0.2, enabled: Bool = true) async throws -> String {
                let query = try GigaAMEncoderFeatures(values: window(first: firstAxis, count: 5).frames.values)
                let transcript = GigaAMTranscript(
                    text: "Alfa",
                    confidence: confidence,
                    words: [.init(text: "Alfa", start: 0, end: 0.2, confidence: confidence)],
                    endOfUtteranceProbability: nil,
                    processingDuration: 0
                )
                return try await GigaAMEncoderDictionary.correct(
                    transcript: transcript,
                    features: query,
                    modelKey: target,
                    words: enabled ? prepared.words : [],
                    entries: entries
                ).text
            }
            expect(try await replay(315, enabled: false) == "Alfa", "No acoustic correction without the transferred references")
            expect(try await replay(315) == "Alpha", "An exact match uses the transferred references")
            expect(try await replay(12) == "Alfa", "Unrelated speech remains unchanged")
            expect(try await replay(315, confidence: 0.95) == "Alfa", "A transfer never bypasses the confidence gate")
        }
        guard let first = term?.references.first else { preconditionFailure("Missing migrated reference") }
        let offClock = [Float](repeating: 0.25, count: 16_001)
        let ending = DictionaryAudioInspection(samples: offClock, recordedSampleCount: offClock.count,
            frames: [window(count: 26).frames], words: [], selectedStart: 0.61,
            selectedEnd: Double(offClock.count) / 16_000)
        let tailRead = PronunciationDictionaryStore.CaptureRead(profiles: [profile], inspections: inspections.mapValues { _ in ending })
        let tail = GigaAMDictionaryAcoustics.Snapshot(modelKey: active, generation: "test", enabled: true,
            entries: entries, pronunciation: tailRead, negatives: nil)
        let completedWindow = window(first: 300, count: 26)
        let wholeCut = try await GigaAMEncoderDictionaryStorage.preparedWords(tail) { input in
            guard input.count == 16_640, input.prefix(offClock.count).elementsEqual(offClock),
                  input.dropFirst(offClock.count).allSatisfy({ $0 == 0 }) else {
                throw PronunciationDictionaryStoreError.inconsistentEnrollment
            }
            return [completedWindow]
        }
        expect(wholeCut.words.first?.term.references.first?.frameCount == 11,
               "A terminal off-clock selection uses one padded forward pass and retains every selected frame")
        let brokenCut = try await GigaAMEncoderDictionaryStorage.preparedWords(tail) { _ in [newWindow] }
        expect(brokenCut.words.isEmpty, "An incomplete or discontinuous output cannot be treated as a complete reference")
        for recordedKey in [legacy, active] {
            let veto = DictionaryNegativeExampleStore.CaptureRead(entryID: entry,
                profileKey: DictionaryNegativeEvidenceResolver.profileKey(profile) + ":shared-features-v1" +
                    (recordedKey == active ? ":" + active : ""),
                modelKey: recordedKey, values: [.init(hiddenSize: 768, values: first.values)])
            let vetoed = try await GigaAMEncoderDictionaryStorage.preparedWords(.init(modelKey: active, generation: "test",
                enabled: true, entries: entries, pronunciation: read, negatives: veto), reencode: reencode)
            expect(vetoed.words.isEmpty, "Vetoes collected before and after the upgrade can both disable a contradictory term")
        }
        let missingPCM = try await GigaAMEncoderDictionaryStorage.preparedWords(snapshot, reencode: { _ in [] })
        expect(missingPCM.words.isEmpty && !GigaAMEncoderDictionaryStorage.canCache(missingPCM),
               "An unavailable re-extraction remains retryable without matching stale vectors")
        do {
            _ = try await GigaAMEncoderDictionaryStorage.preparedWords(snapshot, reencode: { _ in throw CancellationError() })
            preconditionFailure("Cancelled migration returned")
        } catch is CancellationError { checks += 1 }
        do {
            _ = try await GigaAMEncoderDictionaryStorage.preparedWords(snapshot, reencode: { _ in
                read.close()
                return [newWindow]
            })
            preconditionFailure("A closed lease must not publish re-encoded features")
        } catch PronunciationDictionaryStoreError.staleEvidence { checks += 1 }
    }

    static func main() async throws {
        let key = GigaAMEncoderDictionaryStorage.modelKey(fingerprint: "synthetic-artifact-sha256")
        var pcm = [Float](repeating: 0.2, count: 16_000)
        pcm[0] = -1.75; pcm[1] = 2.125
        let words = [ASRWordTiming(text: "Alfa", start: 0.1, end: 0.3), .init(text: "Alfa", start: 0.61, end: 0.77)]
        guard let capture = try await GigaAMEncoderDictionaryStorage.enrollment(samples: pcm, modelKey: key,
            featureFrames: [window(offset: 0.4, first: 20, count: 15)], words: words, focalRange: 9_760..<12_320),
              let inspection = capture.pendingInspection else { preconditionFailure("Missing synthetic enrollment") }
        expect(inspection.samples == pcm && inspection.samples[0] == -1.75 && inspection.samples[1] == 2.125,
            "Original Float32 PCM, including overshoots, is retained without clipping or signal processing")
        expect(capture.extractorVersion == GigaAMEncoderFeatures.extractorVersion && capture.modelKey == key && capture.values.count == 768,
            "Enrollment preserves exact artifact key and native feature recipe")
        expect(capture.sourceFrameCount == 5 && inspection.frames[0].values[25] == 1 && abs(inspection.frames[0].offset - 0.6) < 1e-9,
            "Repeated-word focal range crops the supplied window using its actual nonzero origin")
        expect(inspection.selectedStart == 0.61 && inspection.selectedEnd == 0.77 && inspection.words.count == 2,
            "Selected PCM timing and original word metadata survive enrollment")
        let encoded = try PropertyListEncoder().encode(inspection)
        expect(try PropertyListDecoder().decode(DictionaryAudioInspection.self, from: encoded) == inspection,
            "Float32 audio and learned feature evidence survive the existing inspection format")
        var quiet = [Float](repeating: 0, count: 16_000)
        for i in 4_800..<9_600 { quiet[i] = 0.2 }
        let trimmed = try await GigaAMEncoderDictionaryStorage.enrollment(samples: quiet, modelKey: key,
            featureFrames: [window()], words: [])
        expect(trimmed?.pendingInspection?.samples == quiet && trimmed?.pendingInspection?.selectedStart == 0.18 &&
            trimmed?.pendingInspection?.selectedEnd == 0.72, "Manual enrollment uses existing quiet-edge selection without modifying PCM")
        let partialTail = [Float](repeating: 0.2, count: 16_001)
        let partial = try await GigaAMEncoderDictionaryStorage.enrollment(samples: partialTail, modelKey: key,
            featureFrames: [window()], words: [])
        expect(partial?.pendingInspection?.selectedEnd == 1 && partial?.pendingInspection?.samples == partialTail &&
            partial?.pendingInspection?.recordedSampleCount == 16_001,
            "An implicit manual cut may omit an uncovered partial final frame while preserving exact recorded PCM")
        expect(try await GigaAMEncoderDictionaryStorage.enrollment(samples: partialTail, modelKey: key,
            featureFrames: [window()], words: [], focalRange: 0..<16_001) == nil,
            "An explicit correction range may not silently lose its uncovered final samples")
        expect(try await GigaAMEncoderDictionaryStorage.enrollment(samples: [Float](repeating: 0.2, count: 16_641), modelKey: key,
            featureFrames: [window()], words: []) == nil,
            "A missing feature interval longer than one 40 ms frame is not a partial tail")
        expect(try await GigaAMEncoderDictionaryStorage.enrollment(samples: partialTail, modelKey: key,
            featureFrames: [window(count: 10), window(offset: 0.4, count: 15)], words: []) == nil,
            "Partial-tail handling cannot stitch separate encoder windows")
        expect(try await GigaAMEncoderDictionaryStorage.enrollment(samples: partialTail, modelKey: key,
            featureFrames: [.init(extractorVersion: GigaAMEncoderFeatures.extractorVersion,
                frames: .init(offset: 0, frameDuration: 0.08, hiddenSize: 768, values: window().frames.values))], words: []) == nil,
            "An incompatible feature clock is not eligible for partial-tail handling")
        var ambient = [Float](repeating: 0.004, count: 16_001)
        for index in 4_800..<9_600 { ambient[index] = 0.2 }
        let wordCut = try await GigaAMEncoderDictionaryStorage.enrollment(samples: ambient, modelKey: key,
            featureFrames: [window()], words: [.init(text: "Alfa", start: 0.3, end: 0.6)])
        expect(wordCut?.pendingInspection?.samples == ambient &&
            (0.25...0.3).contains(wordCut?.pendingInspection?.selectedStart ?? -1) &&
            (0.6...0.67).contains(wordCut?.pendingInspection?.selectedEnd ?? -1),
            "CTC word bounds use the existing speech-edge policy instead of learning continuous room noise")
        expect(try await GigaAMEncoderDictionaryStorage.enrollment(samples: pcm, modelKey: key,
            featureFrames: [], words: words) == nil, "Missing learned features cannot trigger another inference")
        expect(try await GigaAMEncoderDictionaryStorage.enrollment(samples: pcm, modelKey: key,
            featureFrames: [window(recipe: "gigaam-mfcc20-delta40ms-v1")], words: words) == nil,
            "Old MFCC evidence is never interpreted as learned encoder states")
        expect(try await GigaAMEncoderDictionaryStorage.enrollment(samples: pcm, modelKey: "old-mfcc-model", featureFrames: [window()], words: words) == nil,
            "A nonnative model key is rejected")
        expect(try await GigaAMEncoderDictionaryStorage.enrollment(samples: pcm, modelKey: key,
            featureFrames: [window(count: 10), window(offset: 0.4, count: 15)], words: [], focalRange: 5_760..<7_040) == nil,
            "A focal occurrence crossing separate windows never stitches feature states")
        var nanPCM = pcm; nanPCM[3] = .nan
        expect(try await GigaAMEncoderDictionaryStorage.enrollment(samples: nanPCM, modelKey: key,
            featureFrames: [window()], words: []) == nil, "Nonfinite PCM fails closed")

        let store = PronunciationDictionaryStore()
        expect(try await GigaAMEncoderDictionaryStorage.validate(captures: [capture, capture, capture], modelKey: key, store: store),
            "Three pending native samples use actual reference calibration")
        expect(await store.reads == 0, "Pending evidence needs no disk read or model access")
        var old = capture; old.extractorVersion = "gigaam-mfcc20-delta40ms-v1"
        expect(!(try await GigaAMEncoderDictionaryStorage.validate(captures: [capture, old, capture], modelKey: key, store: store)), "Mixed feature recipes cannot validate")
        let changedKey = GigaAMEncoderDictionaryStorage.modelKey(fingerprint: "different-artifact-sha256")
        expect(!(try await GigaAMEncoderDictionaryStorage.validate(captures: [capture, capture, capture], modelKey: changedKey, store: store)),
            "Equal feature dimensions cannot authorize evidence from a different model fingerprint")
        var missing = capture; missing.pendingInspection = nil
        expect(!(try await GigaAMEncoderDictionaryStorage.validate(captures: [missing, missing, missing], modelKey: key, store: store)), "Missing persisted features never fall back to PCM re-encoding")
        var badFocal = capture
        badFocal.pendingInspection = .init(samples: pcm, recordedSampleCount: pcm.count, frames: inspection.frames,
            words: [], selectedStart: 0.1, selectedEnd: 0.3)
        expect(!(try await GigaAMEncoderDictionaryStorage.validate(captures: [badFocal, badFocal, badFocal], modelKey: key, store: store)),
            "Stored features must cover the actual selected focal range")

        var inspections: [UUID: DictionaryAudioInspection] = [:]
        var saved = (0..<3).map { i -> PronunciationEnrollmentCapture in
            var value = capture; let id = UUID(); value.inspectionID = id; value.pendingInspection = nil
            value.observedText = "Alfa\(i)"; inspections[id] = inspection; return value
        }
        let savedStore = PronunciationDictionaryStore(inspections: inspections)
        expect(try await GigaAMEncoderDictionaryStorage.validate(captures: saved, modelKey: key, store: savedStore), "Saved samples use only the explicitly passed store")
        expect(await savedStore.reads == 3, "All saved references are read once")
        expect(!(try await GigaAMEncoderDictionaryStorage.validate(captures: saved, modelKey: key, store: store)),
            "Unavailable saved features fail closed without an alternate reader or inference")
        var original = saved[0]; let originalID = UUID(); original.inspectionID = originalID
        inspections[originalID] = inspection; original.sourceRecordingID = UUID(); original.observedText = "Alfo"; original.capturedAt = Date().addingTimeInterval(1)
        saved.append(original)
        let entry = UUID()
        let profile = PronunciationDictionaryProfile(dictionaryEntryID: entry, label: "Alpha", modelKey: key, hiddenSize: 768, enrollments: saved)
        let entries = [SettingsStore.CustomDictionaryEntry(id: entry, triggers: [], replacement: "Alpha")]
        let read = PronunciationDictionaryStore.CaptureRead(profiles: [profile], inspections: inspections)
        let snapshot = GigaAMDictionaryAcoustics.Snapshot(modelKey: key, generation: "frozen", enabled: true, entries: entries, pronunciation: read, negatives: nil)
        let prepared = try await GigaAMEncoderDictionaryStorage.preparedWords(snapshot)
        expect(prepared.words.count == 1 && prepared.words[0].term.references.count == 4, "Pinned original and three isolated samples prepare one native term")
        expect(prepared.words[0].term.observedVariants == ["Alfa0", "Alfa1", "Alfa2", "Alfo"], "All retained observed variants survive active-reference selection")
        expect(read.readCount == 4, "Preparation uses only the pinned capture reader")
        let wrongPins = PronunciationDictionaryStore.CaptureRead(profiles: [profile], inspections: inspections, pinned: [profile.id: Array(saved.prefix(3))])
        expect(GigaAMEncoderDictionaryStorage.admittedReferenceKey(read) != GigaAMEncoderDictionaryStorage.admittedReferenceKey(wrongPins),
            "Identical profile metadata with different admitted references must invalidate provider preparation")
        let unpinned = try await GigaAMEncoderDictionaryStorage.preparedWords(.init(modelKey: key, generation: "frozen", enabled: true,
            entries: entries, pronunciation: wrongPins, negatives: nil))
        expect(unpinned.words.count == 1 && unpinned.words[0].term.references.count == 3,
            "The actually pinned baseline remains usable when optional references were not admitted")
        try await checkMigration(saved, inspections: inspections, entry: entry, pcm: pcm)
        let previousKey = GigaAMEncoderDictionaryStorage.admittedReferenceKey(wrongPins)
        let nextKey = GigaAMEncoderDictionaryStorage.admittedReferenceKey(read)
        let reused = previousKey == nextKey && GigaAMEncoderDictionaryStorage.canCache(unpinned)
        let next = reused ? unpinned : try await GigaAMEncoderDictionaryStorage.preparedWords(snapshot)
        expect(!reused && next.words[0].term.references.count == 4,
            "A newly admitted reference is prepared instead of reusing the three-reference result")
        var missingInspections = inspections
        missingInspections.removeValue(forKey: originalID)
        let missingOptional = PronunciationDictionaryStore.CaptureRead(profiles: [profile], inspections: missingInspections)
        let missingPrepared = try await GigaAMEncoderDictionaryStorage.preparedWords(.init(modelKey: key, generation: "frozen", enabled: true,
            entries: entries, pronunciation: missingOptional, negatives: nil))
        expect(missingPrepared.words.count == 1 && missingPrepared.words[0].term.references.count == 3 &&
            missingPrepared.diagnostics.contains { $0.reason == .invalidReferences }, "Missing optional inspection preserves calibrated manual baseline")
        expect(!GigaAMEncoderDictionaryStorage.canCache(missingPrepared) && GigaAMEncoderDictionaryStorage.canCache(prepared),
            "A transient invalid inspection is retried even when the admitted IDs and metadata do not change")
        var corruptInspections = inspections
        corruptInspections[originalID] = .init(samples: [], recordedSampleCount: 0, frames: [], words: [], selectedStart: 0, selectedEnd: 0)
        let corruptOptional = PronunciationDictionaryStore.CaptureRead(profiles: [profile], inspections: corruptInspections)
        let corruptPrepared = try await GigaAMEncoderDictionaryStorage.preparedWords(.init(modelKey: key, generation: "frozen", enabled: true,
            entries: entries, pronunciation: corruptOptional, negatives: nil))
        expect(corruptPrepared.words.count == 1 && corruptPrepared.words[0].term.references.count == 3 &&
            corruptPrepared.diagnostics.contains { $0.reason == .invalidReferences }, "Corrupt optional inspection preserves calibrated manual baseline")
        let changed = PronunciationDictionaryStore.CaptureRead(profiles: [profile], inspections: inspections)
        let wrongLabel = try await GigaAMEncoderDictionaryStorage.preparedWords(.init(modelKey: key, generation: "frozen", enabled: true,
            entries: [.init(id: entry, triggers: [], replacement: "Beta")], pronunciation: changed, negatives: nil))
        expect(wrongLabel.words.isEmpty && changed.readCount == 0, "A changed dictionary label fails before reading audio")
        let negativeKey = DictionaryNegativeEvidenceResolver.profileKey(profile) + ":shared-features-v1"
        let negatives = DictionaryNegativeExampleStore.CaptureRead(entryID: entry, profileKey: negativeKey, modelKey: key,
            values: [.init(hiddenSize: 768, values: inspection.frames[0].values)])
        let vetoed = try await GigaAMEncoderDictionaryStorage.preparedWords(.init(modelKey: key, generation: "frozen", enabled: true,
            entries: entries, pronunciation: read, negatives: negatives))
        expect(vetoed.words.isEmpty && vetoed.diagnostics.contains { $0.reason == .uncalibrated }, "Exact native negatives prevent contradictory reference calibration")
        let corruptNegatives = DictionaryNegativeExampleStore.CaptureRead(entryID: entry, profileKey: negativeKey, modelKey: key,
            values: [.init(hiddenSize: 40, values: [1])])
        let corrupt = try await GigaAMEncoderDictionaryStorage.preparedWords(.init(modelKey: key, generation: "frozen", enabled: true,
            entries: entries, pronunciation: read, negatives: corruptNegatives))
        expect(corrupt.words.isEmpty, "Corrupt negative evidence disables a term rather than silently removing its veto")
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await GigaAMEncoderDictionaryStorage.enrollment(samples: pcm, modelKey: key, featureFrames: [window()], words: [])
        }
        do { _ = try await cancelled.value; preconditionFailure("Cancelled enrollment returned") }
        catch is CancellationError { checks += 1 }
        print("PASS: encoder storage bridge \(checks) assertions; actual native calibration and preparation, inert scoped storage, no inference")
    }
}
#endif
