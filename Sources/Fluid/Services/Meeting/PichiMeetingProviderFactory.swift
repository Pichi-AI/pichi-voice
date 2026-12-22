import Foundation
import PichiGigaAM

/// Compiled downstream registrations. Adding a provider changes this composition boundary and
/// its inference adapter, without adding model fields to the meeting pipeline or host context.
@MainActor
enum PichiMeetingProviderFactory {
    nonisolated static let gigaamModelID = "gigaam-v3-eou"
    nonisolated static let whisperTinyModelID = "whisper-tiny"
    nonisolated static let parakeetV3ModelID = "parakeet-tdt"
    // Retain the persisted identifier from the first downstream implementation.
    nonisolated static let transcriptOnlyDiarizationFingerprint = "unavailable:gigaam-transcript-only-v1"

    /// Resource reach is part of a registered inference capability, not a model switch
    /// in capture or the coordinator. These conservative admission values still require
    /// sustained inference/thermal measurements on each supported physical device.
    nonisolated struct LiveAdmission: Sendable, Equatable {
        let minimumPhysicalMemoryBytes: UInt64
        let maximumTrackCount: Int
    }

    private nonisolated struct Registration: Sendable {
        let descriptor: MeetingBackendDescriptor
        let onboardingPriority: Int
        let defaultLanguageCode: String
        let providerFactory: @MainActor @Sendable (MeetingFinalProcessingConfiguration) throws -> any TranscriptionProvider
        let configurationSnapshot: @MainActor @Sendable (String, String?, Bool, MeetingSpeakerProcessingMode) -> MeetingFinalProcessingConfiguration
        let speakerProcessingProfiles: [MeetingSpeakerProcessingMode: MeetingNemotronModelProfile]
        let modelsExistOnDisk: @MainActor @Sendable () -> Bool
        let liveAdmission: LiveAdmission
        /// Cheap catalog/file-presence metadata only, never model hashing or preparation.
        let admissionArtifactFingerprint: @MainActor @Sendable () -> String?
        /// The registered adapter promises preparation of an exact installed export does
        /// not install/repair/download resources. Unsupported providers keep their cold path.
        let supportsInstalledIdlePreparation: Bool
        /// Content identity of an installed export that is derived by hashing its weights. The
        /// main-actor step only resolves paths; the returned digest can run detached. Nil when
        /// the snapshot reads its identity from catalog metadata instead.
        var installedArtifactFingerprint: (@MainActor @Sendable () -> @Sendable () throws -> String?)? = nil
    }

    private nonisolated static let registrations: [String: Registration] = [
        PichiMeetingProviderFactory.gigaamModelID: Registration(
            descriptor: MeetingBackendDescriptor(
                id: .gigaam,
                // Version 3 evaluates lexical Unicode scalars directly in optimized builds.
                // Existing retained pins reject earlier timing semantics before preparation.
                version: "3",
                execution: .local,
                supportedLanguageCodes: ["ru"],
                supportedTrackKinds: Set(MeetingAudioTrackKind.allCases),
                supportedFinalPrecisions: [.word, .utterance],
                resultContract: .canonicalEvidence,
                knownLimits: [
                    "GigaAM supports Russian. For English or mixed speech, select a multilingual model.",
                    "Local Russian recognition with GigaAM. Download the compact model or import a verified local export.",
                    "Speaker labels are automatic and can be uncertain in short or overlapping speech.",
                    "Speaker resources prepare automatically. Finish setup before an offline meeting.",
                ],
                analysisSampleRate: 16_000,
                diarizationDependencies: [.speakerSeparation, .voiceMatching],
                allowsTranscriptOnlyOnUnsupportedHardware: true,
                supportedInputs: [.recordedChunks, .boundedMicrophonePCM, .boundedMultiTrackPCM],
                supportedSpeakerProcessingModes: [.afterRecording, .streaming]
            ),
            onboardingPriority: 0,
            defaultLanguageCode: "ru",
            providerFactory: { configuration in
                let store = configuration.asrArtifactDirectory.map { PichiGigaAMModelStore(directory: $0) } ?? .shared
                return PichiGigaAMProvider(modelStore: store, expectedModelFingerprint: configuration.asrArtifactFingerprint)
            },
            configurationSnapshot: { languageCode, artifactFingerprintOverride, diarizationEnabled, processingMode in
                PichiMeetingProviderFactory.gigaamConfiguration(languageCode: languageCode, artifactFingerprintOverride: artifactFingerprintOverride,
                                                               diarizationEnabled: diarizationEnabled, speakerProcessingMode: processingMode)
            },
            speakerProcessingProfiles: [.afterRecording: .fast32SplitW8A8, .streaming: .experimentalFast128FP16CPU],
            modelsExistOnDisk: { PichiGigaAMModelStore.shared.modelsExistOnDisk() },
            // Sustained buffered captions passed on a nominal 4 GB iPad reporting
            // 4,166,696,960 physical bytes. Express this registration in decimal GB.
            liveAdmission: LiveAdmission(minimumPhysicalMemoryBytes: 4_000_000_000, maximumTrackCount: 2),
            admissionArtifactFingerprint: {
                // A fresh install prepares the public export. Complete imports retain priority.
                (try? PichiGigaAMModelStore.shared.installedModelFingerprint()) ?? PichiGigaAMModelStore.shared.defaultModelFingerprint
            }, supportsInstalledIdlePreparation: true
        ),
        PichiMeetingProviderFactory.whisperTinyModelID: Registration(
            descriptor: MeetingBackendDescriptor(
                id: .whisperTiny,
                version: "2",
                execution: .local,
                supportedLanguageCodes: VoiceEngineLanguageCatalog.whisperSupportedLanguageCodes.union(["auto"]),
                supportedTrackKinds: Set(MeetingAudioTrackKind.allCases),
                supportedFinalPrecisions: [.word, .utterance],
                resultContract: .canonicalEvidence,
                knownLimits: [
                    "Whisper Tiny uses a compact model. Speed and memory depend on the device.",
                    "Mixed Russian and English speech may contain errors or transliteration.",
                    "When different people speak in one transcript phrase, speaker labels may remain unknown.",
                    "Speaker resources prepare automatically. Finish setup before an offline meeting.",
                ],
                analysisSampleRate: 16_000,
                diarizationDependencies: [.speakerSeparation, .voiceMatching],
                allowsTranscriptOnlyOnUnsupportedHardware: true,
                supportedInputs: [.recordedChunks, .boundedMicrophonePCM, .boundedMultiTrackPCM],
                pcmObservationPolicy: .init(initialSeconds: 3, intervalSeconds: 3),
                supportedSpeakerProcessingModes: [.afterRecording, .streaming]
            ),
            onboardingPriority: 2,
            defaultLanguageCode: "auto",
            providerFactory: { try WhisperProvider(meetingConfiguration: $0) },
            configurationSnapshot: { languageCode, fingerprint, diarizationEnabled, processingMode in
                MeetingFinalProcessingConfiguration(
                    asrModel: SettingsStore.SpeechModel.whisperTiny.rawValue,
                    asrArtifactFingerprint: fingerprint,
                    asrArtifactDirectory: PichiMeetingProviderFactory.whisperArtifactDirectory,
                    languageCode: languageCode,
                    diarizationFingerprint: PichiMeetingProviderFactory.availableDiarizationFingerprint(enabled: diarizationEnabled,
                        profile: PichiMeetingProviderFactory.registrations[SettingsStore.SpeechModel.whisperTiny.rawValue]?.speakerProcessingProfiles[processingMode] ?? .fast32SplitW8A8,
                        speakerProcessingMode: processingMode),
                    speakerLabelsEnabled: diarizationEnabled, speakerProcessingMode: processingMode
                )
            },
            speakerProcessingProfiles: [.afterRecording: .fast32SplitW8A8, .streaming: .experimentalFast128FP16CPU],
            modelsExistOnDisk: { SettingsStore.SpeechModel.whisperTiny.isInstalled },
            liveAdmission: LiveAdmission(minimumPhysicalMemoryBytes: 2 * 1_073_741_824, maximumTrackCount: 2),
            admissionArtifactFingerprint: { nil }, supportsInstalledIdlePreparation: false,
            installedArtifactFingerprint: {
                WhisperProvider.installedArtifactFingerprintOperation(for: .whisperTiny,
                    directory: PichiMeetingProviderFactory.whisperArtifactDirectory)
            }
        ),
        PichiMeetingProviderFactory.parakeetV3ModelID: parakeetRegistration(
            ParakeetSpeechModelCatalog.v3, backendID: .parakeetV3, onboardingPriority: 1),
        SettingsStore.SpeechModel.parakeetTDTv2.rawValue: parakeetRegistration(
            ParakeetSpeechModelCatalog.v2, backendID: .parakeetV2, onboardingPriority: 3),
        SettingsStore.SpeechModel.fluidParakeetPro.rawValue: parakeetRegistration(
            ParakeetSpeechModelCatalog.pro, backendID: .fluidParakeetPro, onboardingPriority: 4),
    ]

    /// Catalog variants share the same meeting pipeline and resource scopes. Only the
    /// registered model identity, artifact metadata and languages differ.
    private nonisolated static func parakeetRegistration(
        _ catalog: ParakeetSpeechModelCatalog.Descriptor,
        backendID: MeetingBackendID,
        onboardingPriority: Int
    ) -> Registration {
        let profiles: [MeetingSpeakerProcessingMode: MeetingNemotronModelProfile] = [
            .afterRecording: .fast32SplitW8A8, .streaming: .experimentalFast128FP16CPU,
        ]
        let languages = Set(catalog.supportedLanguageCodes).union(catalog.isEnglishOnly ? [] : ["auto"])
        return Registration(
            descriptor: MeetingBackendDescriptor(
                id: backendID, version: "1", execution: .local,
                supportedLanguageCodes: languages,
                supportedTrackKinds: Set(MeetingAudioTrackKind.allCases),
                supportedFinalPrecisions: [.word, .utterance], resultContract: .canonicalEvidence,
                knownLimits: [
                    catalog.cardDescription,
                    "Live text updates in fragments. Speaker labels can be uncertain in short or overlapping speech.",
                    "Speaker resources prepare automatically. Finish setup before an offline meeting.",
                    "Battery use and recognition speed depend on the device. Test longer meetings on your iPad.",
                ],
                analysisSampleRate: 16_000,
                diarizationDependencies: [.speakerSeparation, .voiceMatching],
                allowsTranscriptOnlyOnUnsupportedHardware: true,
                supportedInputs: [.recordedChunks, .boundedMicrophonePCM, .boundedMultiTrackPCM],
                supportedSpeakerProcessingModes: [.afterRecording, .streaming]
            ),
            onboardingPriority: onboardingPriority,
            defaultLanguageCode: catalog.isEnglishOnly ? "en" : "auto",
            providerFactory: { try FluidAudioProvider(meetingConfiguration: $0) },
            configurationSnapshot: { languageCode, fingerprint, diarizationEnabled, processingMode in
                let directory = catalog.cacheDirectory(in: AppBrand.modelsDirectory)
                return MeetingFinalProcessingConfiguration(
                    asrModel: catalog.modelID, asrArtifactFingerprint: fingerprint,
                    asrArtifactDirectory: catalog.artifactsAreComplete(at: directory) ? directory : nil,
                    languageCode: languageCode,
                    diarizationFingerprint: PichiMeetingProviderFactory.availableDiarizationFingerprint(
                        enabled: diarizationEnabled, profile: profiles[processingMode] ?? .fast32SplitW8A8,
                        speakerProcessingMode: processingMode),
                    speakerLabelsEnabled: diarizationEnabled, speakerProcessingMode: processingMode
                )
            },
            speakerProcessingProfiles: profiles,
            modelsExistOnDisk: { SettingsStore.SpeechModel(rawValue: catalog.modelID)?.isInstalled == true },
            liveAdmission: LiveAdmission(minimumPhysicalMemoryBytes: 4 * 1_073_741_824, maximumTrackCount: 2),
            admissionArtifactFingerprint: { nil }, supportsInstalledIdlePreparation: false,
            installedArtifactFingerprint: {
                let directory = catalog.cacheDirectory(in: AppBrand.modelsDirectory)
                return { try catalog.installedArtifactFingerprint(at: directory) }
            }
        )
    }

    nonisolated static func onboardingPriority(for modelID: String) -> Int {
        registrations[modelID]?.onboardingPriority ?? Int.max
    }

    private nonisolated static var whisperArtifactDirectory: URL {
        AppBrand.cachesDirectory.appendingPathComponent("WhisperModels", isDirectory: true)
    }

    nonisolated static func registeredLanguageCodes(for modelID: String) -> Set<String>? {
        self.registrations[modelID]?.descriptor.supportedLanguageCodes
    }

    /// Presentation uses compiled meeting providers, independently of a mutable selection.
    nonisolated static var retranscriptionModels: [SettingsStore.SpeechModel] {
        Set(self.registrations.keys.compactMap(SettingsStore.SpeechModel.init(rawValue:)))
            .union(MeetingProviderOptions.supportedModels).sorted { $0.rawValue < $1.rawValue }
    }

    nonisolated static func registeredBackendDescriptor(for modelID: String) -> MeetingBackendDescriptor? {
        self.registrations[modelID]?.descriptor
    }

    nonisolated static func defaultLanguageCode(for modelID: String) -> String? {
        self.registrations[modelID]?.defaultLanguageCode
    }

    static func registeredModelsExistOnDisk(for modelID: String) -> Bool? {
        self.registrations[modelID]?.modelsExistOnDisk()
    }

    /// The saved meeting language when the model knows it, otherwise the model's own default, which
    /// may be automatic detection. An unregistered model has no list to check against.
    nonisolated static func meetingLanguageCode(saved: String?, modelID: String) -> String {
        guard let registration = self.registrations[modelID] else { return saved ?? "ru" }
        return saved.flatMap { registration.descriptor.supportedLanguageCodes.contains($0) ? $0 : nil }
            ?? registration.defaultLanguageCode
    }

    nonisolated static func registeredLiveAdmission(for modelID: String) -> LiveAdmission? {
        self.registrations[modelID]?.liveAdmission
    }

    nonisolated static func isTranscriptOnlyDiarizationFingerprint(_ value: String?) -> Bool {
        value?.hasPrefix("unavailable:") == true
    }

    static func validateRecordingConfiguration(
        _ configuration: MeetingFinalProcessingConfiguration,
        isAppleSilicon: Bool,
        requiresInstalledArtifact: Bool = false,
        captureMode: MeetingCaptureMode = .inRoom
    ) throws {
        if let descriptor = self.registrations[configuration.asrModel]?.descriptor {
            try descriptor.validateSpeakerProcessingMode(configuration: configuration, mode: captureMode)
        } else if configuration.effectiveSpeakerProcessingMode == .streaming {
            throw MeetingBackendError.unsupportedSpeakerProcessingMode(backend: .productionDefault, mode: .streaming)
        }
        if configuration.speakerLabelsEnabled, configuration.effectiveSpeakerProcessingMode == .streaming {
            _ = try self.modelLocator(for: configuration)
        }
        let options = try MeetingProviderOptions.resolve(configuration)
        guard isAppleSilicon || !options.model.requiresAppleSilicon else {
            throw MeetingProviderOptionsError.unsupportedArchitecture
        }
        if requiresInstalledArtifact,
           configuration.asrArtifactFingerprint?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
            throw MeetingProcessingError.modelUnavailable
        }
    }

    /// Speaker separation is an optional participant of streaming recognition. A recording without
    /// speaker labels streams exactly where its model already streams, and keeps recognition after
    /// Stop everywhere else instead of refusing to record. The streaming runtime needs Apple silicon.
    nonisolated static func applyingTranscriptOnlyStreamingSupport(
        to configuration: MeetingCaptureConfiguration, selectedModelID: String, isAppleSilicon: Bool
    ) -> MeetingCaptureConfiguration {
        guard configuration.speakerLabelsEnabled == false,
              configuration.effectiveSpeakerProcessingMode == .streaming else { return configuration }
        let descriptor: MeetingBackendDescriptor?
        if let requested = configuration.transcriptionBackendID {
            descriptor = self.registrations.values.first { $0.descriptor.id.rawValue == requested }?.descriptor
        } else {
            descriptor = self.registrations[selectedModelID]?.descriptor
        }
        let admission = MeetingFinalProcessingConfiguration(languageCode: configuration.languageCode,
            speakerLabelsEnabled: false, speakerProcessingMode: .streaming)
        if isAppleSilicon, let descriptor,
           (try? descriptor.validatePCMInput(configuration: admission, mode: configuration.mode)) != nil {
            return configuration
        }
        var fallback = configuration
        fallback.speakerProcessingMode = nil
        return fallback
    }

    /// Concrete model selection remains below the generic attempt and capture owners.
    /// Unknown streaming identities are refused instead of choosing the offline graph.
    /// Without speaker labels no speaker model is ever located or opened.
    static func modelLocator(for configuration: MeetingFinalProcessingConfiguration) throws -> MeetingNemotronModelLocator {
        let matched = MeetingNemotronModelProfile.matching(implementationFingerprint: configuration.diarizationFingerprint)
        if configuration.speakerLabelsEnabled, configuration.effectiveSpeakerProcessingMode == .streaming {
            guard let registration = self.registrations[configuration.asrModel],
                  let expected = registration.speakerProcessingProfiles[.streaming], matched == expected,
                  expected.acceptsStreamingImplementationFingerprint(configuration.diarizationFingerprint) else {
                throw MeetingBackendError.unsupportedSpeakerProcessingMode(
                    backend: self.registrations[configuration.asrModel]?.descriptor.id ?? .productionDefault, mode: .streaming)
            }
            let locator = MeetingNemotronModelLocator(profile: expected)
            return expected.verifiesStreamingOwner(implementationFingerprint: configuration.diarizationFingerprint)
                ? locator : locator.withoutOwnerVoiceVerification()
        }
        return MeetingNemotronModelLocator(profile: matched ?? .fast32SplitW8A8)
    }

    static func speakerModelStore(for modelID: String,
                                  speakerProcessingMode: MeetingSpeakerProcessingMode) -> MeetingDiarizationModelStore? {
        let profile = self.registrations[modelID]?.speakerProcessingProfiles[speakerProcessingMode]
            ?? (speakerProcessingMode == .afterRecording ? .fast32SplitW8A8 : nil)
        return profile.map { MeetingDiarizationModelStore.shared(for: $0) }
    }

    static func prepareSpeakerResources(for configuration: MeetingFinalProcessingConfiguration) async throws {
        guard configuration.speakerLabelsEnabled else { return }
        let locator = try self.modelLocator(for: configuration)
        // Streaming capture needs only the continuous speaker graph. Enrollment and the
        // explicit Settings download own optional voice-encoder installation; losing that
        // optional resource must not block capture or trigger a network wait before the mic.
        // The frozen runtime validates it locally; live-capable recipes join bounded
        // owner inference on the existing worker without opening another capture pipeline.
        let dependencies: Set<MeetingDiarizationDependency> = configuration.effectiveSpeakerProcessingMode == .streaming
            ? [.speakerSeparation] : (locator.supportsOwnerVoiceVerification
                ? [.speakerSeparation, .voiceMatching] : [.speakerSeparation])
        try await MeetingDiarizationModelStore.shared(for: locator.profile).prepare(dependencies: dependencies)
    }

    // MARK: - The model and language a meeting really uses

    /// Meetings transcribe with a registered model. A registered dictation choice is used as is; any
    /// other one is served by Fluid Speech Pro, or Parakeet v3 when only that one is installed. Intel
    /// and an explicitly saved backend keep the choice, which recording admission judges as before.
    static func meetingModelID(
        for selectedModelID: String,
        savedBackendID: MeetingBackendID,
        isInstalled: @MainActor (String) -> Bool? = { PichiMeetingProviderFactory.registeredModelsExistOnDisk(for: $0) },
        isAppleSilicon: Bool = CPUArchitecture.isAppleSilicon
    ) -> String {
        guard self.registrations[selectedModelID] == nil, isAppleSilicon,
              savedBackendID == .productionDefault || savedBackendID == .legacyCompatibility else { return selectedModelID }
        let installed = [SettingsStore.SpeechModel.fluidParakeetPro.rawValue, self.parakeetV3ModelID].filter { isInstalled($0) == true }
        return MeetingProviderOptions.defaultModel(installedModelIDs: Set(installed)).rawValue
    }

    static func meetingModelID(for settings: SettingsStore) -> String {
        self.meetingModelID(for: settings.selectedSpeechModel.rawValue, savedBackendID: settings.meetingTranscriptionBackendID)
    }

    /// The registered model for a saved recording that its own backend can never process: the
    /// recording's language is one it does not know, or it cannot run the recording's speaker mode
    /// (a dictation-only model was selected). Recognition after Stop without speaker labels asks for
    /// no mode, as in recording admission. Nil keeps the recording's backend.
    static func replacementModelID(
        for descriptor: MeetingBackendDescriptor,
        languageCode: String,
        speakerMode: MeetingSpeakerProcessingMode,
        speakerLabelsEnabled: Bool,
        preferredModelIDs: [String],
        isInstalled: @MainActor (String) -> Bool? = { PichiMeetingProviderFactory.registeredModelsExistOnDisk(for: $0) },
        isAppleSilicon: Bool = CPUArchitecture.isAppleSilicon
    ) -> String? {
        let asksForMode = speakerLabelsEnabled || speakerMode == .streaming
        func canProcess(_ candidate: MeetingBackendDescriptor) -> Bool {
            candidate.supportedLanguageCodes.contains(languageCode)
                && (!asksForMode || candidate.supportedSpeakerProcessingModes.contains(speakerMode))
        }
        guard descriptor.id == .productionDefault || self.registrations.values.contains(where: { $0.descriptor.id == descriptor.id }),
              !canProcess(descriptor)
        else { return nil }
        let others = self.registrations.sorted { $0.value.onboardingPriority < $1.value.onboardingPriority }.map(\.key)
        let installed = others.filter { isInstalled($0) == true }
        return (preferredModelIDs + installed + others).first { modelID in
            self.registrations[modelID].map { canProcess($0.descriptor) } == true
                && (isAppleSilicon || SettingsStore.SpeechModel(rawValue: modelID)?.requiresAppleSilicon != true)
        }
    }

    static func registerBackends(in registry: MeetingTranscriptionBackendRegistry) {
        for (modelID, registration) in self.registrations {
            registry.register(registration.descriptor.id, descriptor: registration.descriptor) { context in
                MeetingProviderBackedBackend(
                    descriptor: registration.descriptor,
                    providerModelID: modelID,
                    runtimeFactory: context.parakeetNemotronRuntimeFactory,
                    idleResourcePreparation: context.idleResourcePreparation
                )
            }
        }
    }

    static func make(_ configuration: MeetingFinalProcessingConfiguration) throws -> any TranscriptionProvider {
        _ = try MeetingProviderOptions.resolve(configuration)
        if let registration = self.registrations[configuration.asrModel] {
            return try registration.providerFactory(configuration)
        }
        return try FluidAudioProvider(meetingConfiguration: configuration)
    }

    /// Uses the same registered provider constructor and immutable artifact selection as
    /// recording. This capability is explicit because generic prepare() may download.
    static func makeInstalledProviderForIdle(_ configuration: MeetingFinalProcessingConfiguration) throws -> (any TranscriptionProvider)? {
        guard let registration = registrations[configuration.asrModel], registration.supportsInstalledIdlePreparation,
              registration.modelsExistOnDisk() else { return nil }
        try validateRecordingConfiguration(configuration, isAppleSilicon: CPUArchitecture.isAppleSilicon,
            requiresInstalledArtifact: true)
        let provider = try registration.providerFactory(configuration)
        guard provider.modelsExistOnDisk() else { return nil }
        return provider
    }

    static func selectedBackendID(languageCode: String, selectedModelID: String? = nil,
                                  savedBackendID: MeetingBackendID? = nil) -> MeetingBackendID {
        let modelID = selectedModelID ?? SettingsStore.shared.selectedSpeechModel.rawValue
        if let registration = self.registrations[modelID] { return registration.descriptor.id }
        let saved = savedBackendID ?? SettingsStore.shared.meetingTranscriptionBackendID
        // A saved compatibility default is migrated; explicit request overrides remain pinned by the caller.
        return saved == .legacyCompatibility ? .productionDefault : saved
    }

    /// A registered provider's frozen configuration binds ASR and artifact identity. The
    /// generic configuration of an unbound compatibility executor does not bind its ASR model.
    nonisolated static func liveModelID(backendID: MeetingBackendID, configuration: MeetingFinalProcessingConfiguration,
                                       selectedModelID: String) -> String {
        guard self.registrations[configuration.asrModel]?.descriptor.id == backendID else { return selectedModelID }
        return configuration.asrModel
    }

    /// Capability/option admission uses registered metadata only. Installed artifact identity
    /// belongs to the later frozen attempt snapshot. A restricted registration may supply cheap
    /// expected export metadata here; weight verification remains with provider preparation.
    static func validationConfiguration(backendID: MeetingBackendID, languageCode: String,
                                        preferredASRModel: SettingsStore.SpeechModel? = nil,
                                        diarizationEnabled: Bool,
                                        artifactFingerprintOverride: String? = nil,
                                        speakerProcessingMode: MeetingSpeakerProcessingMode = .afterRecording) -> MeetingFinalProcessingConfiguration {
        if let (modelID, registration) = self.registrations.first(where: { $0.value.descriptor.id == backendID }) {
            let diarizationFingerprint = diarizationEnabled && speakerProcessingMode == .streaming
                ? registration.speakerProcessingProfiles[.streaming]?.streamingImplementationFingerprint ?? "unavailable:unsupported-mode"
                : "unavailable:input-admission"
            return MeetingFinalProcessingConfiguration(asrModel: modelID,
                asrArtifactFingerprint: artifactFingerprintOverride ?? registration.admissionArtifactFingerprint(), languageCode: languageCode,
                diarizationFingerprint: diarizationFingerprint, speakerLabelsEnabled: diarizationEnabled,
                speakerProcessingMode: speakerProcessingMode)
        }
        return MeetingFinalProcessingConfiguration(
            preferredASRModel: backendID == .parakeetNemotron ? preferredASRModel : nil, languageCode: languageCode,
            diarizationFingerprint: "unavailable:input-admission", speakerLabelsEnabled: diarizationEnabled,
                speakerProcessingMode: speakerProcessingMode)
    }

    /// The returned value is frozen once per attempt and used by planning, ASR and metadata.
    /// Without an override, a hashing registration digests its installed weights on the
    /// caller's actor; main-actor attempt owners use `frozenConfiguration` instead.
    static func configuration(
        backendID: MeetingBackendID,
        languageCode: String,
        preferredASRModel: SettingsStore.SpeechModel? = nil,
        artifactFingerprintOverride: String? = nil,
        diarizationEnabled: Bool = true,
        speakerProcessingMode: MeetingSpeakerProcessingMode = .afterRecording
    ) -> MeetingFinalProcessingConfiguration {
        if let registration = self.registrations.values.first(where: { $0.descriptor.id == backendID }) {
            let fingerprint = artifactFingerprintOverride ?? registration.installedArtifactFingerprint.flatMap { try? $0()() }
            return registration.configurationSnapshot(languageCode, fingerprint, diarizationEnabled, speakerProcessingMode)
        }
        return MeetingFinalProcessingConfiguration(
            asrArtifactFingerprint: artifactFingerprintOverride,
            preferredASRModel: backendID == .parakeetNemotron ? preferredASRModel : nil, languageCode: languageCode,
                                                  diarizationFingerprint: diarizationEnabled ? MeetingProcessingCheckpoint.currentDiarizationFingerprint : self.transcriptOnlyDiarizationFingerprint,
                                                  speakerLabelsEnabled: diarizationEnabled, speakerProcessingMode: speakerProcessingMode)
    }

    static func configuration(
        asrModel: String,
        languageCode: String,
        artifactFingerprintOverride: String? = nil,
        diarizationEnabled: Bool = true,
        speakerProcessingMode: MeetingSpeakerProcessingMode = .afterRecording
    ) -> MeetingFinalProcessingConfiguration {
        if let registration = self.registrations[asrModel] {
            let fingerprint = artifactFingerprintOverride ?? registration.installedArtifactFingerprint.flatMap { try? $0()() }
            return registration.configurationSnapshot(languageCode, fingerprint, diarizationEnabled, speakerProcessingMode)
        }
        return MeetingFinalProcessingConfiguration(asrModel: asrModel, languageCode: languageCode,
                                                  diarizationFingerprint: diarizationEnabled ? MeetingProcessingCheckpoint.currentDiarizationFingerprint : self.transcriptOnlyDiarizationFingerprint,
                                                  speakerLabelsEnabled: diarizationEnabled, speakerProcessingMode: speakerProcessingMode)
    }

    /// The same frozen snapshot as `configuration(backendID:)`, with installed weights hashed on a
    /// detached task (the retained-pin pattern), so freezing an attempt never stalls the main actor.
    static func frozenConfiguration(
        backendID: MeetingBackendID,
        languageCode: String,
        preferredASRModel: SettingsStore.SpeechModel? = nil,
        artifactFingerprintOverride: String? = nil,
        diarizationEnabled: Bool = true,
        speakerProcessingMode: MeetingSpeakerProcessingMode = .afterRecording
    ) async throws -> MeetingFinalProcessingConfiguration {
        if backendID == .parakeetNemotron {
            let model = MeetingProviderOptions.preferredModel(for: languageCode, selected: preferredASRModel)
            let descriptor = ParakeetSpeechModelCatalog.descriptor(forModelID: model.rawValue)
            let directory = descriptor?.cacheDirectory(in: AppBrand.modelsDirectory)
            let installedFingerprint: String?
            if let descriptor, let directory {
                installedFingerprint = try await self.detachedFingerprint {
                    if let artifactFingerprintOverride {
                        return descriptor.artifactsAreComplete(at: directory) ? artifactFingerprintOverride : nil
                    }
                    return try descriptor.installedArtifactFingerprint(at: directory)
                }
            } else { installedFingerprint = nil }
            return MeetingFinalProcessingConfiguration(asrModel: model.rawValue,
                asrArtifactFingerprint: artifactFingerprintOverride ?? installedFingerprint,
                asrArtifactDirectory: installedFingerprint != nil ? directory : nil,
                languageCode: languageCode,
                diarizationFingerprint: diarizationEnabled ? MeetingProcessingCheckpoint.currentDiarizationFingerprint : self.transcriptOnlyDiarizationFingerprint,
                speakerLabelsEnabled: diarizationEnabled, speakerProcessingMode: speakerProcessingMode)
        }
        guard artifactFingerprintOverride == nil,
              let registration = self.registrations.values.first(where: { $0.descriptor.id == backendID }),
              let fingerprint = registration.installedArtifactFingerprint else {
            return self.configuration(backendID: backendID, languageCode: languageCode,
                preferredASRModel: preferredASRModel,
                artifactFingerprintOverride: artifactFingerprintOverride, diarizationEnabled: diarizationEnabled,
                speakerProcessingMode: speakerProcessingMode)
        }
        let resolved = try await self.detachedFingerprint(fingerprint())
        return registration.configurationSnapshot(languageCode, resolved, diarizationEnabled, speakerProcessingMode)
    }

    static func frozenConfiguration(asrModel: String, languageCode: String) async throws -> MeetingFinalProcessingConfiguration {
        guard let registration = self.registrations[asrModel], let fingerprint = registration.installedArtifactFingerprint else {
            return self.configuration(asrModel: asrModel, languageCode: languageCode)
        }
        let resolved = try await self.detachedFingerprint(fingerprint())
        return registration.configurationSnapshot(languageCode, resolved, true, .afterRecording)
    }

    /// Unreadable or partial exports keep the synchronous builder's nil identity. Cancellation
    /// stops the digest and is rethrown, so it never freezes a missing identity.
    private static func detachedFingerprint(_ digest: @escaping @Sendable () throws -> String?) async throws -> String? {
        let task = Task.detached(priority: .userInitiated) { () throws -> String? in
            do { return try digest() } catch is CancellationError { throw CancellationError() } catch { return nil }
        }
        let fingerprint = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        try Task.checkCancellation()
        return fingerprint
    }

    private static func gigaamConfiguration(
        languageCode: String,
        artifactFingerprintOverride: String?,
        diarizationEnabled: Bool,
        speakerProcessingMode: MeetingSpeakerProcessingMode
    ) -> MeetingFinalProcessingConfiguration {
        let installed = try? PichiGigaAMModelStore.shared.installedModel()
        let artifactFingerprint = installed.flatMap {
            try? PichiGigaAMModelStore(directory: $0.directory).installedModelFingerprint()
        }
        let profile = self.registrations[self.gigaamModelID]?.speakerProcessingProfiles[speakerProcessingMode]
        let diarizationFingerprint = PichiMeetingProviderFactory.availableDiarizationFingerprint(
            enabled: diarizationEnabled, profile: profile ?? .fast32SplitW8A8, speakerProcessingMode: speakerProcessingMode)
        return MeetingFinalProcessingConfiguration(
            asrModel: self.gigaamModelID,
            asrArtifactFingerprint: artifactFingerprintOverride ?? artifactFingerprint,
            asrArtifactDirectory: installed?.directory,
            languageCode: languageCode,
            diarizationFingerprint: diarizationFingerprint,
            speakerLabelsEnabled: diarizationEnabled, speakerProcessingMode: speakerProcessingMode
        )
    }

    private static func availableDiarizationFingerprint(
        enabled: Bool, profile: MeetingNemotronModelProfile = .fast32SplitW8A8,
        speakerProcessingMode: MeetingSpeakerProcessingMode = .afterRecording
    ) -> String {
        guard enabled else { return self.transcriptOnlyDiarizationFingerprint }
        // Streaming requires preparation of this exact profile before capture. A missing
        // candidate must not silently turn the requested processing mode into transcript-only.
        if speakerProcessingMode == .streaming { return profile.streamingImplementationFingerprint }
        #if arch(arm64)
        guard let artifact = try? MeetingNemotronModelLocator(profile: profile).locate(),
              (try? MeetingSpeakerVoiceModelArtifacts.validate()) != nil else { return self.transcriptOnlyDiarizationFingerprint }
        return artifact.implementationFingerprint + ";voice=wespeaker@" + MeetingSpeakerVoiceModelArtifacts.revision
        #else
        return self.transcriptOnlyDiarizationFingerprint
        #endif
    }
}

// Existing downstream source references retain their stable identity; registration owns the ID.
extension MeetingBackendID {
    nonisolated static let gigaam = MeetingBackendID(rawValue: "local-gigaam-v3-eou-v1")
    nonisolated static let whisperTiny = MeetingBackendID(rawValue: "local-whisper-tiny-multilingual-v1")
    nonisolated static let parakeetV3 = MeetingBackendID(rawValue: "local-parakeet-tdt-v3-v1")
    nonisolated static let parakeetV2 = MeetingBackendID(rawValue: "local-parakeet-tdt-v2-v1")
    nonisolated static let fluidParakeetPro = MeetingBackendID(rawValue: "local-fluid-parakeet-pro-v1")
}
