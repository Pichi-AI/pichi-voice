@testable import FluidVoice_Debug
import XCTest

#if arch(arm64)
import FluidAudio

@MainActor
final class ResidentPronunciationTests: XCTestCase {
    func testTrainingAudioChoiceIsIndependentOfDiagnostics() throws {
        let guest = try PichiMeetingGuestProfile()
        defer { guest.restore() }
        let settings = PrivateProfileDefaults.shared
        let learningKey = "DictionarySharedFeatureMatcherEnabled"
        let debug = "DictionaryPronunciationDebugCapture"
        let previous = [learningKey, debug].map { settings.object(forKey: $0) }
        defer {
            for (key, value) in zip([learningKey, debug], previous) { settings.set(value, forKey: key) }
        }
        settings.set(true, forKey: learningKey)
        settings.removeObject(forKey: debug)
        XCTAssertFalse(DictionaryPronunciationExperiment.captureEnabled)
        XCTAssertTrue(DictionaryPronunciationExperiment.keepTrainingExample)
        settings.set(false, forKey: debug)
        XCTAssertFalse(DictionaryPronunciationExperiment.captureEnabled)
        XCTAssertFalse(DictionaryPronunciationExperiment.keepTrainingExample)
        settings.set(true, forKey: debug)
        XCTAssertTrue(DictionaryPronunciationExperiment.captureEnabled)
        XCTAssertTrue(DictionaryPronunciationExperiment.keepTrainingExample)
        settings.set(false, forKey: learningKey)
        XCTAssertFalse(DictionaryPronunciationExperiment.captureEnabled)
        XCTAssertFalse(DictionaryPronunciationExperiment.keepTrainingExample)
    }

    func testOnlyNewEvidenceInTheSameLearningGenerationRequestsAnotherPreparation() {
        let capture = PronunciationEnrollmentCapture(values: [1, 0], sourceFrameCount: 6, modelKey: "parakeet-v2")
        var entry = PronunciationDictionaryProfile(
            dictionaryEntryID: UUID(),
            label: "Synthetic",
            modelKey: capture.modelKey,
            hiddenSize: 2,
            enrollments: [capture, capture, capture]
        )
        for index in entry.enrollments.indices { entry.enrollments[index].inspectionID = UUID() }
        XCTAssertTrue(entry.hasTemporalRecordings)
        let first: FluidAudioProvider.NativeReference = (entry, DictionaryNegativeEvidenceResolver.profileKey(entry))
        entry.enrollments[1].inspectionID = UUID()
        let retrained: FluidAudioProvider.NativeReference = (entry, DictionaryNegativeEvidenceResolver.profileKey(entry))

        func changed(
            from previous: [FluidAudioProvider.NativeReference], to current: [FluidAudioProvider.NativeReference],
            prepared: String? = "A"
        ) -> Bool {
            FluidAudioProvider.TemporalReferenceCache.changedWhileResident(
                previous: previous,
                preparedGeneration: prepared,
                current: current,
                generation: "A"
            )
        }

        XCTAssertFalse(changed(from: [], to: [first], prepared: nil))
        XCTAssertTrue(changed(from: [], to: [first]))
        XCTAssertFalse(changed(from: [first], to: [first]))
        XCTAssertTrue(changed(from: [first], to: [retrained]))
        XCTAssertFalse(changed(from: [retrained], to: [retrained]))
        XCTAssertFalse(changed(from: [first], to: [retrained], prepared: "B"))
    }

    func testFirstReadOfAReadyRecognizerPreparesTrainingSavedWhileItWasBusy() async throws {
        let guest = try PichiMeetingGuestProfile()
        defer { guest.restore() }
        let defaults = PrivateProfileDefaults.shared
        let keys = ["DictionarySharedFeatureMatcherEnabled", "DictionaryPronunciationDebugCapture"]
        let saved = keys.map { defaults.object(forKey: $0) }
        defer {
            for (key, value) in zip(keys, saved) { defaults.set(value, forKey: key) }
        }
        defaults.set(true, forKey: keys[0])
        defaults.removeObject(forKey: keys[1])
        let root = PrivateProfileStorage.current.rootDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = PronunciationDictionaryStore(fileURL: root.appendingPathComponent("training.json"), profile: PrivateProfileStorage.current)
        let entry = SettingsStore.CustomDictionaryEntry(triggers: [], replacement: "Synthetic")
        let provider = FluidAudioProvider(
            modelOverride: .parakeetTDTv2,
            configureWordBoosting: false,
            enhancementOptions: .init(experimentalUnifiedFinalEnabled: false, pronunciationMatchingEnabled: true, customDictionaryEntries: [entry]),
            pronunciationStore: store
        )
        let lease = UUID()
        do {
            try await provider.prepare()
            let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().appendingPathComponent("Resources/dictation_fixture.wav")
            let samples = try AudioConverter().resampleAudioFile(path: fixture.path)
            let result = try await provider.transcribeDictionaryTraining(samples, capturePronunciation: true)
            let capture = try XCTUnwrap(result.pronunciationEnrollment)
            try await store.upsert(
                dictionaryEntryID: entry.id,
                label: entry.replacement,
                modelKey: capture.modelKey,
                enrollments: Array(repeating: capture, count: 3),
                automaticMatchingEnabled: true
            )
            let profiles = await store.allProfiles()
            let profile = try XCTUnwrap(profiles.first)
            XCTAssertTrue(profile.hasTemporalRecordings)
            XCTAssertEqual(Set(profile.enrollments.compactMap(\.inspectionID)).count, 3)
            XCTAssertFalse(provider.hasCachedReferences(for: profile))
            // There is no save notification, streaming preview or final pass to initiate work.
            try provider.beginAdmittedTranscription(leaseID: lease)
            _ = try await provider.refreshPronunciationRoutingForTesting(modelKey: capture.modelKey)
            await provider.pronunciationReferencePreparationTask?.value
            XCTAssertTrue(provider.hasCachedReferences(for: profile))
            XCTAssertTrue(provider.pronunciationReferencesReady)
        } catch {
            await provider.endAdmittedTranscription(leaseID: lease)
            await provider.releaseResidency()
            throw error
        }
        await provider.endAdmittedTranscription(leaseID: lease)
        await provider.releaseResidency()
    }

    func testRemovingTheLastWordRetiresWarmupAtTheNextAdmission() async throws {
        let guest = try PichiMeetingGuestProfile()
        defer { guest.restore() }
        let settings = SettingsStore.shared
        let previous = settings.customDictionaryEntries
        defer { settings.customDictionaryEntries = previous }
        let root = PrivateProfileStorage.current.rootDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = PronunciationDictionaryStore(fileURL: root.appendingPathComponent("words.json"),
                                                  profile: PrivateProfileStorage.current)
        let entry = SettingsStore.CustomDictionaryEntry(triggers: [], replacement: "Synthetic")
        settings.customDictionaryEntries = [entry]
        let provider = FluidAudioProvider(modelOverride: .parakeetTDTv2, configureWordBoosting: false, pronunciationStore: store)
        let capture = PronunciationEnrollmentCapture(values: [1, 0], sourceFrameCount: 6, modelKey: "parakeet-v2")
        try await store.upsert(dictionaryEntryID: entry.id, label: entry.replacement,
                               modelKey: capture.modelKey, enrollments: [capture, capture, capture])
        _ = try await provider.refreshPronunciationRoutingForTesting(modelKey: capture.modelKey)
        let first = UUID()
        try provider.beginAdmittedTranscription(leaseID: first)
        _ = try await provider.refreshPronunciationRoutingForTesting(modelKey: capture.modelKey)
        XCTAssertEqual(provider.pronunciationWarmupProfileCount, 1)
        settings.customDictionaryEntries = []
        try await store.delete(dictionaryEntryID: entry.id)
        _ = try await provider.refreshPronunciationRoutingForTesting(modelKey: capture.modelKey)
        XCTAssertEqual(provider.pronunciationWarmupProfileCount, 1, "The admitted recording keeps its snapshot")
        await provider.endAdmittedTranscription(leaseID: first)
        let second = UUID()
        try provider.beginAdmittedTranscription(leaseID: second)
        _ = try await provider.refreshPronunciationRoutingForTesting(modelKey: capture.modelKey)
        XCTAssertEqual(provider.pronunciationWarmupProfileCount, 0, "The next file cannot warm deleted words")
        await provider.endAdmittedTranscription(leaseID: second)
        await provider.releaseResidency()
    }

    func testEachFileUsesTheDictionaryAtAdmissionEvenWhenTheProviderStaysReady() async throws {
        let guest = try PichiMeetingGuestProfile()
        defer { guest.restore() }
        let root = PrivateProfileStorage.current.rootDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = PronunciationDictionaryStore(fileURL: root.appendingPathComponent("synthetic-words.json"),
                                                  profile: PrivateProfileStorage.current)
        let entry = SettingsStore.CustomDictionaryEntry(triggers: [], replacement: "Synthetic")
        let provider = FluidAudioProvider(
            modelOverride: .parakeetTDTv2, configureWordBoosting: false,
            enhancementOptions: .init(experimentalUnifiedFinalEnabled: false, pronunciationMatchingEnabled: true, customDictionaryEntries: [entry]),
            pronunciationStore: store
        )
        let capture = PronunciationEnrollmentCapture(values: [1, 0], sourceFrameCount: 6, modelKey: "parakeet-v2")
        let empty = try await provider.refreshPronunciationRoutingForTesting(modelKey: capture.modelKey)
        XCTAssertFalse(empty)
        try await store.upsert(dictionaryEntryID: entry.id, label: entry.replacement,
                               modelKey: capture.modelKey, enrollments: [capture, capture, capture])
        let first = UUID()
        try provider.beginAdmittedTranscription(leaseID: first)
        let trained = try await provider.refreshPronunciationRoutingForTesting(modelKey: capture.modelKey)
        XCTAssertTrue(trained)
        try await store.delete(dictionaryEntryID: entry.id)
        try provider.beginAdmittedTranscription(leaseID: first)
        let laterChunk = try await provider.refreshPronunciationRoutingForTesting(modelKey: capture.modelKey)
        XCTAssertTrue(laterChunk)
        await provider.endAdmittedTranscription(leaseID: first)
        let second = UUID()
        try provider.beginAdmittedTranscription(leaseID: second)
        let deleted = try await provider.refreshPronunciationRoutingForTesting(modelKey: capture.modelKey)
        XCTAssertFalse(deleted)
        await provider.endAdmittedTranscription(leaseID: second)
    }
}
#endif
