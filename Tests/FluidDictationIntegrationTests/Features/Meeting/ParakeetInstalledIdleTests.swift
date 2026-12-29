#if arch(arm64)
import FluidAudio
import Foundation
import XCTest
#if os(iOS)
@testable import PichiVoiceMobile
#else
@testable import FluidVoice_Debug
#endif

@MainActor
final class ParakeetInstalledIdleTests: XCTestCase {
    private typealias Factory = PichiMeetingProviderFactory
    private typealias Configuration = MeetingFinalProcessingConfiguration
    private let catalog = ParakeetSpeechModelCatalog.v3

    private func configuration(
        _ directory: URL?, digest: String? = "sha256:synthetic", model: String = Factory.parakeetV3ModelID,
        language: String = "en", labels: Bool = false, mode: MeetingSpeakerProcessingMode = .streaming
    ) -> Configuration {
        Configuration(
            asrModel: model,
            asrArtifactFingerprint: digest,
            asrArtifactDirectory: directory,
            languageCode: language,
            diarizationFingerprint: labels ? MeetingNemotronModelProfile.experimentalFast128FP16CPU.streamingImplementationFingerprint
                : Factory.transcriptOnlyDiarizationFingerprint,
            speakerLabelsEnabled: labels,
            speakerProcessingMode: mode
        )
    }

    /// Satisfy installation metadata and the real digest. Invalid JSON stops FluidAudio
    /// before Core ML opens anything. Never put a fixture into the actual model cache.
    private func installation() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let directory = self.catalog.cacheDirectory(in: root)
        self.addTeardownBlock { try FileManager.default.removeItem(at: root) }
        for name in self.catalog.requiredModelNames {
            let bundle = directory.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: bundle.appendingPathComponent("weights"), withIntermediateDirectories: true)
            for file in ["coremldata.bin", "metadata.json", "weights/weight.bin"] {
                try Data([1]).write(to: bundle.appendingPathComponent(file))
            }
        }
        try Data("invalid".utf8).write(to: directory.appendingPathComponent(self.catalog.vocabularyFile))
        return directory
    }

    private func pinned(_ directory: URL) throws -> Configuration {
        self.configuration(directory, digest: try XCTUnwrap(self.catalog.installedArtifactFingerprint(at: directory)))
    }

    func testStreamingPinWorksWithOrWithoutLabelsAndUnsupportedProvidersStayCold() throws {
        let directory = try self.installation()
        let configuration = try self.pinned(directory)
        XCTAssertTrue(Factory.matchesInstalledIdleArtifact(configuration, installedDirectory: directory))
        XCTAssertTrue(Factory.matchesInstalledIdleArtifact(self.configuration(directory, labels: true), installedDirectory: directory))
        XCTAssertFalse(Factory.matchesInstalledIdleArtifact(self.configuration(directory, mode: .afterRecording), installedDirectory: directory))
        for model in [SettingsStore.SpeechModel.parakeetTDTv2.rawValue, SettingsStore.SpeechModel.fluidParakeetPro.rawValue,
                      Factory.whisperTinyModelID, "unregistered"] {
            XCTAssertNil(try Factory.makeInstalledProviderForIdle(self.configuration(directory, model: model)))
        }
        #if os(macOS)
        XCTAssertNil(try Factory.makeInstalledProviderForIdle(configuration))
        #endif
    }

    func testUnstableInstallationCannotTurnAMissingPinIntoADownload() throws {
        let directory = try self.installation()
        let other = try self.installation()
        let frozen = try self.pinned(directory)
        XCTAssertFalse(Factory.matchesInstalledIdleArtifact(self.configuration(nil, digest: frozen.asrArtifactFingerprint), installedDirectory: directory))
        XCTAssertFalse(Factory.matchesInstalledIdleArtifact(frozen, installedDirectory: nil))
        XCTAssertFalse(Factory.matchesInstalledIdleArtifact(frozen, installedDirectory: other))
        let remote = try XCTUnwrap(URL(string: "https://invalid.example/model"))
        XCTAssertFalse(Factory.matchesInstalledIdleArtifact(self.configuration(remote), installedDirectory: remote))
        for digest: String? in [nil, "", "  "] {
            let missing = self.configuration(directory, digest: digest)
            XCTAssertThrowsError(try Factory.validateRecordingConfiguration(missing, isAppleSilicon: true, requiresInstalledArtifact: true))
        }
        let unsupported = self.configuration(directory, language: "zz")
        XCTAssertThrowsError(try Factory.validateRecordingConfiguration(unsupported, isAppleSilicon: true, requiresInstalledArtifact: true))
        XCTAssertThrowsError(try Factory.validateRecordingConfiguration(frozen, isAppleSilicon: false, requiresInstalledArtifact: true))
        let badProfile = Configuration(
            asrModel: frozen.asrModel,
            asrArtifactFingerprint: frozen.asrArtifactFingerprint,
            asrArtifactDirectory: directory,
            diarizationFingerprint: "unrecognized",
            speakerLabelsEnabled: true,
            speakerProcessingMode: .streaming
        )
        XCTAssertThrowsError(try Factory.validateRecordingConfiguration(badProfile, isAppleSilicon: true, requiresInstalledArtifact: true))
    }

    func testRemovedInstallationIsNotRecreatedAtPreparation() async throws {
        let directory = try self.installation()
        let provider = try Factory.make(self.pinned(directory))
        try FileManager.default.removeItem(at: directory)
        do {
            try await provider.prepare { _ in XCTFail("Preparation started without a local installation") }
            XCTFail("An absent pinned directory cannot be prepared")
        } catch {
            XCTAssertEqual((error as NSError).domain, "FluidAudioProvider")
            XCTAssertEqual((error as NSError).code, -4)
        }
        await provider.releaseResidency()
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }

    func testDisappearanceDuringInspectionPreservesEveryRemainingFile() async throws {
        let directory = try self.installation()
        let configuration = try self.pinned(directory)
        let provider = try XCTUnwrap(Factory.make(configuration) as? FluidAudioProvider)
        let missing = directory.appendingPathComponent("Encoder.mlmodelc/weights/weight.bin")
        let before = try FileManager.default.subpathsOfDirectory(atPath: directory.path)
        var removed = false
        do {
            try await provider.prepare { progress in
                guard progress.phase == .preparingDownload else { return }
                do {
                    try FileManager.default.removeItem(at: missing)
                    removed = true
                } catch { XCTFail("Failed to stage the race: \(error)") }
            }
            XCTFail("An incomplete model cannot become ready")
        } catch {
            XCTAssertEqual((error as NSError).domain, "FluidAudioProvider")
            XCTAssertEqual((error as NSError).code, -5)
        }
        await provider.releaseResidency()
        XCTAssertTrue(removed)
        XCTAssertFalse(provider.shouldClearCacheAfterCancellation)
        XCTAssertFalse(provider.isReady)
        XCTAssertEqual(try Set(FileManager.default.subpathsOfDirectory(atPath: directory.path)),
                       Set(before).subtracting(["Encoder.mlmodelc/weights/weight.bin"]))
    }

    func testReplacedArtifactIsRejectedBeforeOpeningAndPreserved() async throws {
        let directory = try self.installation()
        let configuration = try self.pinned(directory)
        let provider = try Factory.make(configuration)
        try Data("replacement".utf8).write(to: directory.appendingPathComponent(self.catalog.vocabularyFile))
        let replacement = try XCTUnwrap(self.catalog.installedArtifactFingerprint(at: directory))
        XCTAssertNotEqual(replacement, configuration.asrArtifactFingerprint)
        do {
            try await provider.prepare(progressHandler: nil)
            XCTFail("A complete replacement is a different artifact")
        } catch {
            XCTAssertEqual((error as NSError).domain, "FluidAudioProvider")
            XCTAssertEqual((error as NSError).code, -5)
        }
        await provider.releaseResidency()
        XCTAssertEqual(try self.catalog.installedArtifactFingerprint(at: directory), replacement)
    }

    func testInvalidLocalVocabularyFailsWithoutRecoveryOrCacheChanges() async throws {
        let directory = try self.installation()
        let configuration = try self.pinned(directory)
        let provider = try Factory.make(configuration)
        var phases: [ModelPreparationPhase] = []
        do {
            try await provider.prepare { phases.append($0.phase) }
            XCTFail("The synthetic vocabulary is invalid")
        } catch AsrModelsError.loadingFailed {
            // The installed-only loader read the pinned vocabulary.
        }
        await provider.releaseResidency()
        XCTAssertEqual(phases, [.preparingDownload, .loading])
        XCTAssertFalse(provider.isReady)
        XCTAssertEqual(try self.catalog.installedArtifactFingerprint(at: directory), configuration.asrArtifactFingerprint)
    }

    func testCancellationAtLocalOpenLeavesThePinIntact() async throws {
        let directory = try self.installation()
        let configuration = try self.pinned(directory)
        let provider = try Factory.make(configuration)
        let prepared = MeetingASRPreparedProvider(configuration: configuration, provider: provider)
        let task = Task { @MainActor in
            try await provider.prepare { progress in
                if progress.phase == .loading { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        do {
            try await task.value
            XCTFail("Cancelled load succeeded")
        } catch is CancellationError {}
        await prepared.cleanup()
        XCTAssertFalse(provider.isReady)
        XCTAssertThrowsError(try prepared.take(matching: configuration))
        XCTAssertEqual(try self.catalog.installedArtifactFingerprint(at: directory), configuration.asrArtifactFingerprint)
    }

    /// Only the native recognizer is replaced. The transfer, claim, cancellation
    /// and final unload all go through the ordinary meeting ownership scopes.
    @MainActor
    private final class Speech: TranscriptionProvider {
        let name = "Synthetic Parakeet"
        let isAvailable = true
        var isReady = false
        var preparations = 0
        var releases = 0
        var samples: [Float] = []
        func prepare(progressHandler: ((ModelPreparationProgress) -> Void)?) async throws {
            self.preparations += 1
            self.isReady = true
        }
        func transcribe(_ samples: [Float]) async throws -> ASRTranscriptionResult {
            self.samples += samples
            return .init(text: "")
        }
        func releaseResidency() async {
            self.releases += 1
            self.isReady = false
        }
    }

    func testExactTransferIsSingleUseAndOnlyTheRecordingReleasesIt() async throws {
        let configuration = try self.pinned(self.installation())
        let speech = Speech()
        try await speech.prepare(progressHandler: nil)
        let parked = MeetingASRPreparedProvider(configuration: configuration, provider: speech)
        let lease = ASRActivityLease(id: UUID(), activity: .meeting)
        let owner = MeetingASRPreparationOwner(
            isActiveLease: { $0 == lease },
            isUserDownloadInProgress: { false },
            retireDictationResources: { _ in },
            makeProvider: { _ in
                XCTFail("Recreated an installed provider")
                throw CancellationError()
            },
            prepareProvider: { _, _, _ in XCTFail("Repeated native preparation") },
            drainExecutor: { _ in }
        )
        let samples: [Float] = [0.1, -0.2, 0.3, 0.4]
        try await MeetingASRPreparedScope().run(
            lease: lease,
            attemptID: UUID(),
            configuration: configuration,
            owner: owner,
            preparedProvider: parked,
            isActiveLease: { $0 == lease }
        ) { adopted in
            XCTAssertTrue((adopted as? Speech) === speech)
            XCTAssertThrowsError(try parked.take(matching: configuration))
            await parked.cleanup()
            XCTAssertEqual(speech.releases, 0)
            _ = try await adopted.transcribe(samples)
        }
        await parked.cleanup()
        XCTAssertEqual(speech.preparations, 1)
        XCTAssertEqual(speech.samples, samples)
        XCTAssertEqual(speech.releases, 1)
        XCTAssertFalse(owner.isClaimed)
    }

    func testChangedConfigurationOrCancelledClaimCannotConsumeParkedProvider() async throws {
        let directory = try self.installation()
        let configuration = try self.pinned(directory)
        let digest = configuration.asrArtifactFingerprint
        let speech = Speech()
        try await speech.prepare(progressHandler: nil)
        let parked = MeetingASRPreparedProvider(configuration: configuration, provider: speech)
        for changed in [
            self.configuration(directory, digest: digest, language: "ru"),
            self.configuration(directory, digest: digest, labels: true),
            self.configuration(directory, digest: "replacement"),
            self.configuration(try self.installation(), digest: digest)
        ] {
            XCTAssertThrowsError(try parked.take(matching: changed)) {
                XCTAssertEqual($0 as? MeetingASRPreparationError, .invalidPreparedProvider)
            }
        }
        let cancelled = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            XCTAssertThrowsError(try parked.take(matching: configuration)) { XCTAssertTrue($0 is CancellationError) }
            await parked.cleanup()
        }
        try await cancelled.value
        await parked.cleanup()
        XCTAssertEqual(speech.releases, 1)
        XCTAssertThrowsError(try parked.take(matching: configuration))
    }

    func testClosingProfileAdmissionOrMemoryPressureJoinsIdleRelease() async throws {
        let configuration = try self.pinned(self.installation())
        for memoryPressure in [false, true] {
            let speech = Speech()
            let parked = MeetingASRPreparedProvider(configuration: configuration, provider: speech)
            let ready = self.expectation(description: "Provider prepared")
            let controller = MeetingIdlePreparationController<MeetingIdlePreparationToken>(
                prepare: {
                    try await speech.prepare(progressHandler: nil)
                    ready.fulfill()
                    return MeetingIdlePreparationToken(id: UUID())
                },
                release: { _ in await parked.cleanup() })
            func input(admission: Bool) -> MeetingIdlePreparationController<MeetingIdlePreparationToken>.Input {
                .init(
                    isSceneActive: true,
                    isUIReady: admission,
                    preparationEnabled: true,
                    configurationIdentity: configuration.identityFingerprint,
                    hasRecordingActivity: false,
                    hasOtherModelWork: false
                )
            }
            await controller.update(input(admission: true))
            await self.fulfillment(of: [ready], timeout: 2)
            if memoryPressure {
                await controller.didReceiveMemoryWarning()
            } else {
                await controller.update(input(admission: false))
            }
            XCTAssertEqual(speech.releases, 1)
            XCTAssertThrowsError(try parked.take(matching: configuration))
            await controller.shutdown()
            XCTAssertEqual(speech.releases, 1)
        }
    }
}
#endif
