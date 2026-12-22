import AppKit
import CoreMedia
@testable import FluidVoice_Debug
import Foundation
import SwiftUI
import XCTest

/// The model and language a meeting really uses: what the settings offer, what a new recording
/// freezes, and which model takes over a saved recording its own one can never process.
@MainActor
final class MeetingModelLanguageTests: XCTestCase {
    private typealias Model = SettingsStore.SpeechModel
    private typealias Factory = PichiMeetingProviderFactory

    private let registered: [(model: Model, defaultLanguage: String)] = [
        (.gigaam, "ru"), (.parakeetTDT, "auto"), (.whisperTiny, "auto"), (.parakeetTDTv2, "en"), (.fluidParakeetPro, "auto"),
    ]
    private let unregistered: [Model] = [.whisperBase, .whisperSmall, .cohereTranscribeSixBit, .nemotronStreaming, .appleSpeech]

    private func makeSettings(_ model: Model? = nil) throws -> (SettingsStore, UserDefaults) {
        let suite = "MeetingModelLanguageTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        self.addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        if let model { defaults.set(model.rawValue, forKey: SettingsStore.Keys.selectedSpeechModel) }
        defaults.set(MeetingBackendID.productionDefault.rawValue, forKey: SettingsStore.Keys.meetingTranscriptionBackendID)
        return (SettingsStore(defaults: defaults, initializeDesktop: false), defaults)
    }

    // MARK: - Languages per model

    func testEveryRegisteredModelKeepsALanguageItKnowsAndReplacesOneItDoesNot() throws {
        for (model, defaultLanguage) in self.registered {
            let codes = try XCTUnwrap(Factory.registeredLanguageCodes(for: model.rawValue), "\(model)")
            XCTAssertTrue(codes.contains(defaultLanguage), "\(model)")
            XCTAssertEqual(Factory.meetingLanguageCode(saved: nil, modelID: model.rawValue), defaultLanguage, "\(model)")
            XCTAssertEqual(Factory.meetingLanguageCode(saved: "xx", modelID: model.rawValue), defaultLanguage, "\(model)")
            for code in ["ru", "en", "de", "zh", "auto"] {
                XCTAssertEqual(Factory.meetingLanguageCode(saved: code, modelID: model.rawValue),
                               codes.contains(code) ? code : defaultLanguage, "\(model) \(code)")
            }
        }
        XCTAssertEqual(Factory.meetingLanguageCode(saved: "de", modelID: "unknown-model"), "de")
        XCTAssertEqual(Factory.meetingLanguageCode(saved: nil, modelID: "unknown-model"), "ru")
    }

    func testSettingsListTheModelsOwnLanguagesWithAutomaticDetectionFirst() {
        let locale = Locale(identifier: "en")
        for (model, _) in self.registered {
            let options = MeetingRecordingSettings.languageOptions(modelID: model.rawValue, locale: locale)
            XCTAssertEqual(Set(options.map(\.code)), Factory.registeredLanguageCodes(for: model.rawValue), "\(model)")
            XCTAssertEqual(options.count, Set(options.map(\.code)).count, "\(model)")
            XCTAssertFalse(options.contains { $0.name.isEmpty }, "\(model)")
            if options.contains(where: { $0.code == "auto" }) { XCTAssertEqual(options.first?.code, "auto", "\(model)") }
        }
        XCTAssertEqual(MeetingRecordingSettings.languageOptions(modelID: Model.gigaam.rawValue, locale: locale).map(\.name), ["Russian"])
        XCTAssertEqual(MeetingRecordingSettings.languageName("ru", locale: Locale(identifier: "ru")), "Русский")
    }

    func testSettingsNameTheModelMeetingsUse() {
        let locale = Locale(identifier: "en")
        let same = MeetingRecordingSettings.languageDetail(selected: .gigaam, meeting: .gigaam, locale: locale)
        XCTAssertTrue(same.contains(Model.gigaam.displayName))
        XCTAssertFalse(same.contains("no meeting mode"))
        let substituted = MeetingRecordingSettings.languageDetail(selected: .whisperBase, meeting: .parakeetTDT, locale: locale)
        XCTAssertTrue(substituted.contains(Model.whisperBase.displayName))
        XCTAssertTrue(substituted.contains(Model.parakeetTDT.displayName))
        XCTAssertTrue(MeetingRecordingSettings.languageDetail(selected: .whisperBase, meeting: .whisperBase, locale: locale)
            .contains("Intel"))
    }

    // MARK: - The model a meeting uses

    func testRegisteredSelectionIsTheMeetingModel() {
        for (model, _) in self.registered {
            XCTAssertEqual(Factory.meetingModelID(for: model.rawValue, savedBackendID: .productionDefault,
                                                  isInstalled: { _ in true }, isAppleSilicon: true), model.rawValue)
        }
    }

    func testDictationOnlySelectionUsesAnInstalledMeetingModel() {
        let cases: [(installed: Set<Model>, expected: Model)] = [
            ([], .fluidParakeetPro), ([.parakeetTDT], .parakeetTDT),
            ([.fluidParakeetPro], .fluidParakeetPro), ([.parakeetTDT, .fluidParakeetPro], .fluidParakeetPro),
        ]
        for model in self.unregistered {
            for (installed, expected) in cases {
                XCTAssertEqual(Factory.meetingModelID(for: model.rawValue, savedBackendID: .productionDefault,
                    isInstalled: { id in installed.contains { $0.rawValue == id } }, isAppleSilicon: true),
                    expected.rawValue, "\(model) \(installed)")
            }
            XCTAssertEqual(Factory.meetingModelID(for: model.rawValue, savedBackendID: .productionDefault,
                isInstalled: { _ in true }, isAppleSilicon: false), model.rawValue, "Intel keeps the selection")
            XCTAssertEqual(Factory.meetingModelID(for: model.rawValue, savedBackendID: .gigaam,
                isInstalled: { _ in true }, isAppleSilicon: true), model.rawValue, "A saved backend keeps the selection")
        }
    }

    // MARK: - The model for a saved recording

    private func replacement(_ model: Model?, language: String, mode: MeetingSpeakerProcessingMode = .afterRecording,
                             labels: Bool = true, preferred: [Model] = [], appleSilicon: Bool = true) throws -> String? {
        let registry = MeetingTranscriptionBackendRegistry.makeDefault()
        let id = model.flatMap { Factory.registeredBackendDescriptor(for: $0.rawValue)?.id } ?? .parakeetNemotron
        return Factory.replacementModelID(for: try XCTUnwrap(registry.descriptor(for: id)), languageCode: language,
            speakerMode: mode, speakerLabelsEnabled: labels, preferredModelIDs: preferred.map(\.rawValue),
            isInstalled: { _ in false }, isAppleSilicon: appleSilicon)
    }

    func testRecordingKeepsItsModelWhenThatModelCanProcessIt() throws {
        XCTAssertNil(try self.replacement(.gigaam, language: "ru", mode: .streaming))
        XCTAssertNil(try self.replacement(.parakeetTDT, language: "de"))
        XCTAssertNil(try self.replacement(nil, language: "en"))
        XCTAssertNil(try self.replacement(nil, language: "en", labels: false))
    }

    func testRedoInAnotherLanguageMovesToAModelThatKnowsIt() throws {
        XCTAssertEqual(try self.replacement(.gigaam, language: "en", preferred: [.parakeetTDT]), Model.parakeetTDT.rawValue)
        XCTAssertEqual(try self.replacement(.gigaam, language: "en", preferred: [.gigaam, .whisperTiny]), Model.whisperTiny.rawValue)
        XCTAssertEqual(try self.replacement(.parakeetTDTv2, language: "ru"), Model.gigaam.rawValue)
        XCTAssertEqual(try self.replacement(.parakeetTDT, language: "zh"), Model.whisperTiny.rawValue)
        // Intel cannot run the Apple silicon models, whatever the order.
        XCTAssertEqual(try self.replacement(.parakeetTDTv2, language: "de", preferred: [.parakeetTDT], appleSilicon: false),
                       Model.whisperTiny.rawValue)
    }

    func testRecordingWhoseModelHasNoSpeakerModeMovesToARegisteredOne() throws {
        for labels in [true, false] {
            XCTAssertEqual(try self.replacement(nil, language: "en", mode: .streaming, labels: labels, preferred: [.fluidParakeetPro]),
                           Model.fluidParakeetPro.rawValue, "Streaming needs a model that can, with or without speaker labels")
        }
        XCTAssertNil(Factory.replacementModelID(
            for: MeetingBackendDescriptor(id: MeetingBackendID(rawValue: "fixture"), version: "1", execution: .local,
                supportedLanguageCodes: ["en"], supportedTrackKinds: [.microphone], supportedFinalPrecisions: [.word],
                resultContract: .legacyResult, knownLimits: []),
            languageCode: "ru", speakerMode: .streaming, speakerLabelsEnabled: true, preferredModelIDs: []),
            "Another backend is never replaced")
    }

    // MARK: - Starting a recording

    private func start(model: Model, language: String, speakerMode: MeetingSpeakerProcessingMode,
                       labels: Bool = true) async throws -> (MeetingSession, SettingsStore) {
        let (settings, _) = try self.makeSettings(model)
        let directory = self.makeTempDirectory()
        self.addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let capture = ModelLanguageCapture()
        capture.tracks = [self.makeTrack(chunks: [])]
        let coordinator = MeetingSessionCoordinator(store: MeetingSessionStore(rootDirectory: directory), capture: capture,
            processing: ModelLanguageProcessing(), audioArbiter: ModelLanguageArbiter(), settings: settings,
            registeredModelsExistOnDisk: { _ in true })
        self.addTeardownBlock { @MainActor in await coordinator.shutdownForTermination() }
        var configuration = self.makeConfiguration(language: language)
        configuration.audioStorageMode = .retainedFiles
        configuration.speakerProcessingMode = speakerMode
        configuration.speakerLabelsEnabled = labels
        return (try await coordinator.startRecording(configuration: configuration), settings)
    }

    func testRecordingWithADictationOnlyModelIsPinnedToTheMeetingModel() async throws {
        let (session, settings) = try await self.start(model: .whisperBase, language: "en", speakerMode: .streaming)
        XCTAssertEqual(session.recordingASRModel, Model.fluidParakeetPro.rawValue)
        XCTAssertEqual(session.recordingBackendID, MeetingBackendID.fluidParakeetPro.rawValue)
        XCTAssertEqual(session.languageCode, "en")
        XCTAssertEqual(settings.selectedSpeechModel, .whisperBase, "Dictation keeps its model")
    }

    /// Whether a recording without speaker labels streams depends on the model it records with. The
    /// dictation-only choice cannot stream and must not send it back to recognition after Stop.
    func testRecordingWithoutLabelsStreamsOnTheMeetingModel() async throws {
        let (session, _) = try await self.start(model: .whisperBase, language: "en", speakerMode: .streaming, labels: false)
        XCTAssertEqual(session.recordingASRModel, Model.fluidParakeetPro.rawValue)
        XCTAssertEqual(session.effectiveSpeakerProcessingMode, .streaming)
        XCTAssertEqual(session.speakerLabelsEnabled, false)
    }

    func testRecordingNeverStartsInALanguageItsModelDoesNotKnow() async throws {
        let (session, _) = try await self.start(model: .gigaam, language: "de", speakerMode: .streaming)
        XCTAssertEqual(session.recordingASRModel, Model.gigaam.rawValue)
        XCTAssertEqual(session.languageCode, "ru")
    }

    // MARK: - Processing a saved recording again

    /// The pipeline asks its registry for a backend once it has decided which model processes the
    /// recording, so a recording registry shows that decision without loading a model.
    private func chosenBackend(for session: MeetingSession, settings: SettingsStore) async throws -> MeetingBackendID? {
        let registry = MeetingTranscriptionBackendRegistry(defaultBackendID: .gigaam)
        var chosen: MeetingBackendID?
        for (model, _) in self.registered {
            let source = try XCTUnwrap(Factory.registeredBackendDescriptor(for: model.rawValue))
            let descriptor = self.fixtureDescriptor(like: source)
            registry.register(source.id, descriptor: descriptor) { _ in
                chosen = source.id
                return StoppingBackend(descriptor: descriptor)
            }
        }
        let pipeline = MeetingProcessingPipeline(
            asrServiceProvider: { XCTFail("Choosing a backend does not load a model"); return ASRService() },
            managesModelResidency: false,
            settings: settings,
            serializationGate: MeetingProcessingSerializationGate(),
            backendRegistry: registry,
            prepareDiarizationDependencies: { _ in }
        )
        do {
            _ = try await pipeline.process(session: session, sessionDirectory: FileManager.default.temporaryDirectory,
                                           progress: { _ in })
            XCTFail("The fixture backend stops the attempt")
        } catch is StoppingBackend.Stopped {}
        return chosen
    }

    private func fixtureDescriptor(like source: MeetingBackendDescriptor) -> MeetingBackendDescriptor {
        MeetingBackendDescriptor(id: source.id, version: source.version, execution: .local,
            supportedLanguageCodes: source.supportedLanguageCodes, supportedTrackKinds: source.supportedTrackKinds,
            supportedFinalPrecisions: source.supportedFinalPrecisions, resultContract: .legacyResult, knownLimits: [],
            supportedSpeakerProcessingModes: source.supportedSpeakerProcessingModes)
    }

    func testRedoInEnglishOfARussianOnlyRecordingUsesAnotherModel() async throws {
        let (settings, _) = try self.makeSettings(.gigaam)
        var session = self.savedSession(language: "en", recordedWith: .gigaam)
        session.processingAttempts = [self.completedAttempt(model: .gigaam, language: "ru")]
        let chosen = try await self.chosenBackend(for: session, settings: settings)
        XCTAssertNotNil(chosen)
        XCTAssertNotEqual(chosen, .gigaam)
    }

    func testRetryOfARecordingSavedInALanguageItsModelDoesNotKnowRecovers() async throws {
        let (settings, _) = try self.makeSettings(.parakeetTDT)
        let session = self.savedSession(language: "de", recordedWith: .gigaam)
        let chosen = try await self.chosenBackend(for: session, settings: settings)
        XCTAssertNotNil(chosen)
        XCTAssertNotEqual(chosen, .gigaam)
    }

    func testRetryKeepsTheRecordingModelWhenItKnowsTheLanguage() async throws {
        let (settings, _) = try self.makeSettings(.parakeetTDT)
        let chosen = try await self.chosenBackend(for: self.savedSession(language: "ru", recordedWith: .gigaam), settings: settings)
        XCTAssertEqual(chosen, .gigaam)
    }

    func testIdlePreparationWarmsTheMeetingModelNotADictationOnlyOne() async throws {
        let (settings, _) = try self.makeSettings(.whisperBase)
        let registry = MeetingTranscriptionBackendRegistry(defaultBackendID: .gigaam)
        var prepared: [MeetingBackendID] = []
        for (model, _) in self.registered {
            let source = try XCTUnwrap(Factory.registeredBackendDescriptor(for: model.rawValue))
            let descriptor = self.fixtureDescriptor(like: source)
            registry.register(source.id, descriptor: descriptor) { _ in
                prepared.append(source.id)
                return StoppingBackend(descriptor: descriptor)
            }
        }
        let pipeline = MeetingProcessingPipeline(
            asrServiceProvider: { XCTFail("Choosing a backend does not load a model"); return ASRService() },
            managesModelResidency: false, settings: settings, backendRegistry: registry)
        pipeline.idlePreparedResourceOwner = MeetingIdlePreparedResourceOwner(residency: MeetingModelResidencyCoordinator())

        _ = try await pipeline.prepareSelectedIdleResources(isInstalled: { $0 == Model.fluidParakeetPro.rawValue })

        let meetingBackend = Factory.registeredBackendDescriptor(for: Model.fluidParakeetPro.rawValue)?.id
        XCTAssertEqual(prepared, [try XCTUnwrap(meetingBackend)])
    }

    // MARK: - Onboarding language for dictation models with their own setting

    func testActivatingAModelAdoptsTheOnboardingLanguageOnce() throws {
        let (settings, defaults) = try self.makeSettings()
        settings.onboardingSelectedLanguageID = "ru"
        settings.selectedSpeechModel = .nemotronStreaming
        XCTAssertEqual(settings.selectedNemotronLanguage.rawValue.prefix(2), "ru")
        settings.selectedSpeechModel = .cohereTranscribeSixBit
        XCTAssertNil(defaults.string(forKey: SettingsStore.Keys.selectedCohereLanguage), "Cohere has no Russian")
        XCTAssertEqual(settings.selectedCohereLanguage, .english)

        let (german, _) = try self.makeSettings()
        german.onboardingSelectedLanguageID = "de"
        german.selectedSpeechModel = .cohereTranscribeSixBit
        XCTAssertEqual(german.selectedCohereLanguage, .german)
    }

    func testActivatingAModelNeverChangesASavedLanguage() throws {
        let (settings, _) = try self.makeSettings()
        settings.onboardingSelectedLanguageID = "ru"
        settings.selectedCohereLanguage = .french
        settings.selectedNemotronLanguage = .auto
        settings.selectedSpeechModel = .cohereTranscribeSixBit
        settings.selectedSpeechModel = .nemotronOffline
        XCTAssertEqual(settings.selectedCohereLanguage, .french)
        XCTAssertEqual(settings.selectedNemotronLanguage, .auto)
    }

    func testNemotronDetectsAnOnboardingLanguageItDoesNotList() throws {
        let (settings, _) = try self.makeSettings()
        settings.onboardingSelectedLanguageID = "zz"
        settings.selectedSpeechModel = .nemotronStreaming
        XCTAssertEqual(settings.selectedNemotronLanguage, .auto)
        let (untouched, defaults) = try self.makeSettings()
        untouched.selectedSpeechModel = .nemotronStreaming
        XCTAssertNil(defaults.string(forKey: SettingsStore.Keys.selectedNemotronLanguage), "No onboarding answer, no change")
    }

    // MARK: - The settings sheet

    private final class SheetProbe: ObservableObject {
        @Published var draft = MeetingTranscriptionSetupDraft()
        var saves = 0
    }

    /// Draws the settings again when the draft changes, as the page that owns the draft does.
    private struct SettingsOwner: View {
        @ObservedObject var probe: SheetProbe
        let settings: (Binding<MeetingTranscriptionSetupDraft>) -> MeetingRecordingSettings

        var body: some View { self.settings(self.$probe.draft) }
    }

    /// Hosts the settings in a window. `onCancel` is the page's own part of Cancel: it puts the saved draft back.
    private func openSettings(model: Model, language: String, isFirstSetup: Bool,
                              onCancel: @escaping (SheetProbe) -> Void = { _ in }) async throws -> (probe: SheetProbe, window: NSWindow)
    {
        let settings = SettingsStore.shared
        let defaults = UserDefaults.standard
        let key = SettingsStore.Keys.selectedSpeechModel
        let previous = defaults.object(forKey: key)
        self.addTeardownBlock {
            if let previous { UserDefaults.standard.set(previous, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
        }
        settings.selectedSpeechModel = model
        let probe = SheetProbe()
        probe.draft.languageCode = language
        probe.draft.mode = .inRoom
        let microphone = MeetingMicrophoneOption(identity: .init(captureDeviceID: "mic-1", displayName: "Mic"))
        probe.draft.selectedMicrophoneID = microphone.id
        let view = SettingsOwner(probe: probe) { draft in
            MeetingRecordingSettings(
                draft: draft,
                retentionPolicy: .constant(settings.meetingAudioRetentionPolicy),
                applications: [],
                microphones: [microphone],
                readiness: .checking,
                isFirstSetup: isFirstSetup,
                onRefreshSources: {},
                onOpenMicrophoneSettings: {},
                onOpenScreenRecordingSettings: {},
                onOpenVoiceEngine: {},
                onCancel: { onCancel(probe) },
                onSave: { probe.saves += 1; return true }
            )
        }
        let window = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 820, height: 2400), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view.appTheme(.adaptive(accent: FluidBrandColors.blue, colorScheme: .light)))
        self.addTeardownBlock { @MainActor in
            window.contentView = nil
            window.close()
        }
        for _ in 0..<20 {
            window.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        return (probe, window)
    }

    /// Presses Return, the shortcut of Save. The page offers Save only for edits or a first setup.
    private func openSheetAndPressSave(model: Model, language: String) async throws -> SheetProbe {
        let (probe, window) = try await self.openSettings(model: model, language: language, isFirstSetup: true)
        let returnKey = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
            isARepeat: false, keyCode: 36))
        _ = window.performKeyEquivalent(with: returnKey)
        for _ in 0..<5 { try await Task.sleep(nanoseconds: 10_000_000) }
        return probe
    }

    func testSaveWorksForAutomaticDetectionAndForADictationOnlyModel() async throws {
        for (model, language) in [(Model.parakeetTDT, "auto"), (.whisperTiny, "auto"), (.fluidParakeetPro, "auto"),
                                  (.gigaam, "ru"), (.whisperBase, "en")]
        {
            let probe = try await self.openSheetAndPressSave(model: model, language: language)
            XCTAssertEqual(probe.saves, 1, "\(model) \(language)")
            XCTAssertEqual(probe.draft.languageCode, language, "\(model)")
        }
    }

    func testSheetMovesALanguageTheModelDoesNotKnowToOneItDoes() async throws {
        let probe = try await self.openSheetAndPressSave(model: .gigaam, language: "de")
        XCTAssertEqual(probe.draft.languageCode, "ru")
        XCTAssertEqual(probe.saves, 1)
    }

    /// The draft that Cancel puts back can come from another model, so its language is checked like any other.
    func testCancelReturnsToALanguageTheModelKnows() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let (probe, window) = try await self.openSettings(model: .gigaam, language: "ru", isFirstSetup: false) { probe in
            probe.draft.languageCode = "de"
        }
        window.orderFrontRegardless()
        let root = try XCTUnwrap(window.contentView)
        func cancelButton(isShown: Bool) async throws -> NSObject? {
            let deadline = Date().addingTimeInterval(3)
            var button: NSObject?
            repeat {
                root.layoutSubtreeIfNeeded()
                button = AccessibilityTree.elements(labelled: AppLocalization.text("Cancel"), under: root).first
                if (button != nil) == isShown { break }
                try await Task.sleep(for: .milliseconds(20))
            } while Date() < deadline
            return button
        }

        let toggle = try XCTUnwrap(AccessibilityTree.element("meeting.settings.follow-call-microphone", under: root))
        let untouched = try await cancelButton(isShown: false)
        XCTAssertNil(untouched, "Nothing is edited yet")
        AccessibilityTree.press(toggle)
        let button = try await cancelButton(isShown: true)
        AccessibilityTree.press(try XCTUnwrap(button, "An edit brings Cancel"))

        XCTAssertEqual(probe.draft.languageCode, "ru")
        let afterCancel = try await cancelButton(isShown: false)
        XCTAssertNil(afterCancel, "The corrected language is not an edit of the user's")
        XCTAssertEqual(probe.saves, 0)
    }

    // MARK: - Fixtures

    private func makeTempDirectory() -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeetingModelLanguageTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func makeConfiguration(language: String) -> MeetingCaptureConfiguration {
        MeetingCaptureConfiguration(mode: .inRoom, title: "Model language fixture", languageCode: language,
                                    microphone: MeetingMicrophoneIdentity(captureDeviceID: "mic-1", displayName: "Mic"))
    }

    private func makeTrack(chunks: [MeetingAudioChunk]) -> MeetingAudioTrack {
        MeetingAudioTrack(id: UUID(), kind: .microphone, sourceIdentifier: "mic-1", sourceDisplayName: "Mic", format: nil,
            timebase: MeetingTimebaseMetadata(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1,
                                              firstPresentationTime: nil),
            health: .waiting, chunks: chunks)
    }

    private func savedSession(language: String, recordedWith model: Model) -> MeetingSession {
        var session = MeetingSession(configuration: self.makeConfiguration(language: language),
            timebase: MeetingTimebaseMetadata(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1,
                                              firstPresentationTime: nil))
        session.speakerProcessingMode = .afterRecording
        let chunk = MeetingAudioChunk(id: UUID(), sequence: 0, relativeFilePath: "tracks/microphone/chunk_0.caf",
            presentationStart: MeetingMediaTime(value: 0, timescale: 1000),
            presentationEnd: MeetingMediaTime(value: 1000, timescale: 1000),
            discontinuities: [], sha256: "abc123", byteCount: 128, finalizationState: .finalized)
        session.audioTracks = [self.makeTrack(chunks: [chunk])]
        session.recordingASRModel = model.rawValue
        session.recordingBackendID = Factory.registeredBackendDescriptor(for: model.rawValue)?.id.rawValue
        return session
    }

    private func completedAttempt(model: Model, language: String) -> MeetingProcessingAttempt {
        MeetingProcessingAttempt(id: UUID(), startedAt: Date(), completedAt: Date(), stage: .completed,
            pipelineVersion: MeetingProcessingPipeline.pipelineVersion, asrProvider: "fixture", asrModel: model.rawValue,
            languageCode: language, diarizationModel: nil, lastCompletedTrackID: nil, errorCode: nil)
    }
}

/// Ends an attempt right after the pipeline has chosen its backend.
@MainActor
private final class StoppingBackend: MeetingTranscriptionBackend {
    struct Stopped: Error {}
    let descriptor: MeetingBackendDescriptor
    init(descriptor: MeetingBackendDescriptor) { self.descriptor = descriptor }

    func plan(_ request: MeetingBackendRequest) throws -> MeetingBackendPlan { throw Stopped() }

    func execute(plan: MeetingBackendPlan, manifest: MeetingAnalysisManifest?,
                 progress: @escaping @MainActor (MeetingProcessingStage) -> Void) async throws -> MeetingBackendOutcome
    {
        throw Stopped()
    }
}

private final class ModelLanguageCapture: MeetingCaptureControlling, @unchecked Sendable {
    var tracks: [MeetingAudioTrack] = []

    func preflightPermissions() async throws {}

    func start(
        session: MeetingSession,
        configuration: MeetingCaptureConfiguration,
        sessionDirectory: URL,
        eventHandler: @escaping @Sendable (MeetingCaptureEvent) -> Void,
        liveAudioHandler: (@Sendable (MeetingAudioTrackKind, CMSampleBuffer) -> Void)?
    ) async throws -> MeetingCaptureStartResult {
        .init(tracks: self.tracks, firstPresentationTime: nil)
    }

    func stop(sessionID: MeetingSessionID) async throws -> MeetingCaptureStopResult {
        .init(tracks: self.tracks, stoppedAt: Date())
    }

    func shutdownForTermination() async {}
}

@MainActor
private final class ModelLanguageArbiter: MeetingAudioActivityArbitrating {
    func acquireMeetingCapture() async throws -> MeetingAudioActivityLease { .init(id: UUID()) }
    func release(_ lease: MeetingAudioActivityLease) async {}
}

@MainActor
private final class ModelLanguageProcessing: MeetingProcessingControlling {
    func validateMemoryAudioInput(configuration: MeetingCaptureConfiguration, backendID: MeetingBackendID) throws -> MeetingBackendDescriptor {
        guard let descriptor = MeetingTranscriptionBackendRegistry.makeDefault().descriptor(for: backendID) else {
            throw MeetingBackendError.unknownBackend(backendID)
        }
        return descriptor
    }

    func prepareMemoryAudio(session: MeetingSession, sessionDirectory: URL,
                            checkpoint: @escaping @MainActor (MeetingPCMTranscriptBatch) async throws -> Void) async throws {}

    func cancelMemoryAudio(sessionID: MeetingSessionID) async {}

    func process(session: MeetingSession, sessionDirectory: URL,
                 progress: @escaping @MainActor (MeetingProcessingStage) -> Void) async throws -> MeetingProcessingResult
    {
        MeetingProcessingResult(speakers: session.speakers, segments: session.transcriptSegments,
            attempt: MeetingProcessingAttempt(id: UUID(), startedAt: session.startedAt, completedAt: Date(), stage: .completed,
                pipelineVersion: MeetingProcessingPipeline.pipelineVersion, asrProvider: "fixture", asrModel: "fixture",
                diarizationModel: nil, lastCompletedTrackID: nil, errorCode: nil))
    }
}
