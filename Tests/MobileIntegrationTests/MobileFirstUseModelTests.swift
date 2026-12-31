import AVFoundation
import CoreMedia
import Foundation
import PichiGigaAM
@testable import PichiVoiceMobile
import SwiftUI
import UIKit
import XCTest

/// The elements of a hosted SwiftUI page as VoiceOver finds them.
@MainActor
enum AccessiblePage {
    /// SwiftUI builds its accessible elements only for somebody who reads them. Call the result to stop.
    static func startReading() -> () -> Void {
        let library = dlopen("/usr/lib/libAccessibility.dylib", RTLD_NOW)
        let setReader = dlsym(library, "_AXSSetAutomationEnabled").map { unsafeBitCast($0, to: (@convention(c) (Int32) -> Void).self) }
        let hasReader = dlsym(library, "_AXSAutomationEnabled").map { unsafeBitCast($0, to: (@convention(c) () -> Int32).self) }
        let before = hasReader?() ?? 0
        setReader?(1)
        return { setReader?(before) }
    }

    static func element(_ identifier: String, in object: NSObject) -> NSObject? {
        self.first(in: object) {
            let name = #selector(getter: UIAccessibilityIdentification.accessibilityIdentifier)
            return $0.responds(to: name) && $0.perform(name)?.takeUnretainedValue() as? String == identifier
        }
    }

    static func shows(_ text: String, in object: NSObject) -> Bool {
        self.first(in: object) { $0.accessibilityLabel?.contains(text) == true } != nil
    }

    private static func first(in object: NSObject, where matches: (NSObject) -> Bool) -> NSObject? {
        if matches(object) { return object }
        let count = object.accessibilityElementCount(), children = count == NSNotFound || count < 0 ? [] : (0..<count).compactMap {
            object.accessibilityElement(at: $0) as? NSObject
        }
        for child in children + ((object as? UIView)?.subviews ?? []) {
            if let found = self.first(in: child, where: matches) { return found }
        }
        return nil
    }
}

/// The actual mobile composition and ASR operation run here. Only provider transport and
/// microphone permission are controlled, so these tests never download weights or record audio.
@MainActor
final class MobileFirstUseModelTests: XCTestCase {
    private var hasSyntheticProfile = false

    /// Explicit device maintenance after the user chooses Tiny. Ordinary test runs
    /// never change real preferences; this invokes the same operation as Settings.
    func testAuthorizedPhysicalDeviceActivationOfWhisperTiny() async throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Requires the explicitly authorized physical device")
        #else
        guard ProcessInfo.processInfo.environment["PICHI_ACTIVATE_DEVICE_WHISPER_TINY"] == "1" else {
            throw XCTSkip("Real device model selection requires an explicit opt-in")
        }
        let settings = SettingsStore.shared
        let saveAudio = settings.meetingSaveAudio
        let privacy = settings.meetingPIIRedactionEnabled
        let speakers = settings.meetingSpeakerLabelsEnabled
        try await AppServices.shared.asr.activateModel(.whisperTiny)
        XCTAssertEqual(settings.selectedSpeechModel, .whisperTiny)
        XCTAssertEqual(settings.meetingTranscriptionBackendID,
            PichiMeetingProviderFactory.registeredBackendDescriptor(for: SettingsStore.SpeechModel.whisperTiny.rawValue)?.id)
        XCTAssertEqual(settings.meetingSaveAudio, saveAudio)
        XCTAssertEqual(settings.meetingPIIRedactionEnabled, privacy)
        XCTAssertEqual(settings.meetingSpeakerLabelsEnabled, speakers)
        if ProcessInfo.processInfo.environment["PICHI_ENABLE_DEVICE_PII"] == "1" {
            // An explicitly requested privacy operation uses the same local service
            // and setting as the privacy screen, after the unchanged model operation.
            try await AppServices.shared.transcriptPrivacy.prepare()
            settings.meetingPIIRedactionEnabled = true
            XCTAssertTrue(settings.meetingPIIRedactionEnabled)
            try await AppServices.shared.transcriptPrivacy.unload()
        }
        XCTAssertTrue(UserDefaults.standard.synchronize())
        #endif
    }

    /// Restore only the preference snapshot explicitly supplied by the physical test owner.
    func testAuthorizedPhysicalRestoreTestPreferences() async throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Requires the explicitly authorized physical device")
        #else
        guard let raw = ProcessInfo.processInfo.environment["PICHI_RESTORE_DEVICE_PREFERENCES"] else {
            throw XCTSkip("Restoring real device preferences requires an explicit snapshot")
        }
        struct Preferences: Decodable {
            let speechModel: String
            let saveAudio: Bool
            let pii: Bool
            let speakerLabels: Bool
        }
        let data = Data(raw.utf8)
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let expectedKeys: Set<String> = ["speechModel", "saveAudio", "pii", "speakerLabels"]
        XCTAssertEqual(Set(object.keys), expectedKeys)
        guard Set(object.keys) == expectedKeys else { return }
        let preferences = try JSONDecoder().decode(Preferences.self, from: data)
        let model = try XCTUnwrap(SettingsStore.SpeechModel(rawValue: preferences.speechModel))
        let asr = AppServices.shared.asr
        _ = try XCTUnwrap(asr.availableMeetingModels.first { $0 == model }, "Unsupported mobile speech model")
        let backend = try XCTUnwrap(PichiMeetingProviderFactory.registeredBackendDescriptor(for: model.rawValue))
        let installed = try await asr.modelIsInstalled(model)
        XCTAssertTrue(installed, "Preference restoration must use an already installed model")
        guard installed else { return }

        try await asr.activateModel(model)
        let settings = SettingsStore.shared
        settings.meetingSaveAudio = preferences.saveAudio
        settings.meetingPIIRedactionEnabled = preferences.pii
        settings.meetingSpeakerLabelsEnabled = preferences.speakerLabels
        XCTAssertEqual(settings.selectedSpeechModel, model)
        XCTAssertEqual(settings.meetingTranscriptionBackendID, backend.id)
        XCTAssertEqual(settings.meetingSaveAudio, preferences.saveAudio)
        XCTAssertEqual(settings.meetingPIIRedactionEnabled, preferences.pii)
        XCTAssertEqual(settings.meetingSpeakerLabelsEnabled, preferences.speakerLabels)
        XCTAssertTrue(UserDefaults.standard.synchronize())
        #endif
    }

    /// The injected fixture owns its admission and preserves the hosted app's
    /// original privacy gate after every later resource teardown has joined.
    private func admitSyntheticProfileIfNeeded() {
        guard !hasSyntheticProfile else { return }
        let original = PrivateProfileStorage.current
        let originalAdmission = PrivateProfileStorage.acceptsNewWork
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("MobileFirstUseModelTests.Profile." + UUID().uuidString, isDirectory: true)
        PrivateProfileStorage.select(.init(id: "guest", context: nil, generation: UUID(),
            rootDirectory: root, legacyRootDirectory: root, isReadable: true))
        hasSyntheticProfile = true
        // Registered before callers add consumer/lease cleanup, so LIFO teardown
        // restores this profile only after those owned resources have drained.
        addTeardownBlock { [weak self] in
            let owner = self
            await MainActor.run {
                PrivateProfileStorage.select(original)
                if !originalAdmission { PrivateProfileStorage.closeAdmission() }
                owner?.hasSyntheticProfile = false
                if FileManager.default.fileExists(atPath: root.path) {
                    do { try FileManager.default.removeItem(at: root) }
                    catch { XCTFail("Synthetic hosted profile cleanup failed") }
                }
            }
        }
    }

    private func settings() throws -> (SettingsStore, UserDefaults, String) {
        admitSyntheticProfileIfNeeded()
        let name = "MobileFirstUseModelTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        self.addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        return (SettingsStore(defaults: defaults), defaults, name)
    }

    func testDesktopIndicPreferenceCannotSelectAnUnavailableMobileEngine() async throws {
        let (settings, _, _) = try self.settings()
        settings.selectedSpeechModel = .indic
        XCTAssertEqual(settings.selectedSpeechModel, .defaultModel)
        XCTAssertFalse(SettingsStore.SpeechModel.availableModels.contains(.indic))
        XCTAssertFalse(SettingsStore.SpeechModel.indic.isInstalled)
        let probe = SpeechModelInstallationSnapshot.Probe(modelID: SettingsStore.SpeechModel.indic.id, kind: .indic)
        let installed = try await SpeechModelInstallationSnapshot.scan([probe])
        XCTAssertTrue(installed.isEmpty)
    }

    private func services(settings: SettingsStore, capture: FirstUsePermissionProbe,
                          root: URL) -> AppServices {
        AppServices(store: MeetingSessionStore(rootDirectory: root), capture: capture, settings: settings,
                    meetingModelResidency: MeetingModelResidencyCoordinator(),
                    microphoneResolver: { _ in .init(captureDeviceID: "synthetic", displayName: "Synthetic microphone") })
    }

    private func configuration(_ services: AppServices) async throws -> MeetingCaptureConfiguration {
        var result = try await services.meetingSessionCoordinator.defaultConfiguration(mode: .inRoom, title: "Synthetic first meeting")
        result.speakerLabelsEnabled = false
        result.piiRedactionEnabled = false
        return result
    }

    private func assertCapture(_ capture: FirstUsePermissionProbe, permissions: Int = 0,
                               file: StaticString = #filePath, line: UInt = #line) async {
        let permissionCount = await capture.permissionCount
        let captureCount = await capture.captureCount
        XCTAssertEqual(permissionCount, permissions, file: file, line: line)
        XCTAssertEqual(captureCount, 0, file: file, line: line)
    }

    func testFreshRussianProductDefaultsToGigaAMAndKeepsChoiceAcrossInterfaceChanges() throws {
        let (settings, defaults, _) = try self.settings()
        XCTAssertEqual(settings.interfaceLanguage, .russian)
        XCTAssertEqual(settings.selectedSpeechModel, .gigaam)
        settings.interfaceLanguage = .english
        XCTAssertEqual(settings.selectedSpeechModel, .gigaam)
        XCTAssertEqual(SettingsStore(defaults: defaults).selectedSpeechModel, .gigaam)
        for model: SettingsStore.SpeechModel in [.whisperTiny, .parakeetTDT] {
            settings.selectedSpeechModel = model
            settings.interfaceLanguage = .russian
            XCTAssertEqual(settings.selectedSpeechModel, model)
            settings.interfaceLanguage = .english
            XCTAssertEqual(SettingsStore(defaults: defaults).selectedSpeechModel, model)
        }
        XCTAssertEqual(PichiMeetingProviderFactory.registeredLanguageCodes(for: SettingsStore.SpeechModel.gigaam.rawValue), ["ru"])
    }

    func testAQuickerModelIsOfferedOnlyToWhoeverNeedsAndCanUseIt() throws {
        let (settings, defaults, _) = try self.settings()
        let speed = MeetingRecognizerSpeed(defaults: defaults)
        let slow = SettingsStore.SpeechModel.parakeetTDT, quick = SettingsStore.SpeechModel.gigaam
        func offer(_ available: [SettingsStore.SpeechModel] = [slow, quick]) -> SettingsStore.SpeechModel? {
            MobileSpeechModelAdvice.quickerModel(settings: settings, available: available, speed: speed)
        }
        func language(_ code: String?) {
            var saved = settings.meetingRecordingDefaults
            saved.languageCode = code
            settings.meetingRecordingDefaults = saved
        }
        settings.selectedSpeechModel = slow
        language("ru")
        XCTAssertNil(offer(), "Nobody knows yet how fast the model is here")
        for _ in 0..<2 { speed.measured(9, heard: 3, by: slow.rawValue) }
        XCTAssertEqual(offer(), quick)
        XCTAssertEqual(settings.selectedSpeechModel, slow, "An offer changes nothing")
        XCTAssertNil(offer([slow]))
        language("en")
        XCTAssertNil(offer(), "The quicker model knows Russian only")
        for automatic in ["auto", nil] {
            language(automatic)
            XCTAssertEqual(offer() != nil, AppLocalization.language == .russian)
        }
        language("ru")
        for _ in 0..<2 { speed.measured(9, heard: 3, by: quick.rawValue) }
        XCTAssertNil(offer(), "The other model is slow here too")
        speed.measured(0.5, heard: 3, by: quick.rawValue)
        XCTAssertEqual(offer(), quick)
        settings.selectedSpeechModel = quick
        XCTAssertNil(offer())
    }

    /// The real page of the models: its first section offers the quicker model, and one tap selects it.
    func testTheVoiceEnginePageOffersTheQuickerModelAndATapSelectsIt() async throws {
        let (settings, defaults, name) = try self.settings()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        let services = self.services(settings: settings, capture: FirstUsePermissionProbe(), root: root)
        addTeardownBlock { @MainActor in
            await services.shutdownForTermination()
            if FileManager.default.fileExists(atPath: root.path) { try FileManager.default.removeItem(at: root) }
        }
        let slow = SettingsStore.SpeechModel.parakeetTDT, speed = MeetingRecognizerSpeed(defaults: defaults)
        for model in [slow, .gigaam] { services.asr.modelProvidersForTesting[model] = FirstUseProvider(installed: true) }
        settings.selectedSpeechModel = slow
        settings.meetingRecordingDefaults.languageCode = "ru"
        for _ in 0..<2 { speed.measured(9, heard: 3, by: slow.rawValue) }

        let stopReading = AccessiblePage.startReading()
        defer { stopReading() }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow), window = UIWindow(windowScene: scene)
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKeyAndVisible() }
        window.rootViewController = UIHostingController(rootView: AdaptiveAppTheme(accent: settings.accentColor) {
            MobileVoiceEngineSettings(asr: services.asr, reportError: { XCTFail("\($0)") }, settings: settings, speed: speed)
        })
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        func list(in view: UIView) -> UICollectionView? {
            view as? UICollectionView ?? view.subviews.lazy.compactMap { list(in: $0) }.first
        }
        func wait(_ what: String, _ condition: () -> Bool) async throws {
            for _ in 0..<400 where !condition() { try await Task.sleep(for: .milliseconds(25)) }
            XCTAssertTrue(condition(), what)
        }
        let page = try XCTUnwrap(list(in: window)), models = services.asr.availableMeetingModels.count
        try await wait("the offer with its button") { page.numberOfSections == models + 1 && page.numberOfItems(inSection: 0) == 2 }
        // As VoiceOver presses it: the element of the page itself, not a call beside it.
        var button: NSObject?
        try await wait("the button to be there") {
            button = AccessiblePage.element("model.advice.activate", in: page)
            return button != nil
        }
        for style in [UIUserInterfaceStyle.light, .dark] {
            window.overrideUserInterfaceStyle = style
            try await Task.sleep(for: .milliseconds(200))
            let attachment = XCTAttachment(image: UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            })
            attachment.name = "slow-model-advice-\(UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone")-\(style == .dark ? "dark" : "light")"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        button = AccessiblePage.element("model.advice.activate", in: page)
        XCTAssertEqual(button?.accessibilityActivate(), true)
        try await wait("the choice") { settings.selectedSpeechModel == .gigaam }
        XCTAssertEqual(settings.meetingTranscriptionBackendID,
            PichiMeetingProviderFactory.registeredBackendDescriptor(for: SettingsStore.SpeechModel.gigaam.rawValue)?.id)
        try await wait("the offer to leave") { page.numberOfSections == models }
    }

    func testInjectedServiceTerminationDoesNotCloseAnotherCompositionModelAdmission() async throws {
        let (firstSettings, _, firstName) = try self.settings()
        let (secondSettings, _, secondName) = try self.settings()
        let firstRoot = FileManager.default.temporaryDirectory.appendingPathComponent(firstName)
        let secondRoot = FileManager.default.temporaryDirectory.appendingPathComponent(secondName)
        let first = self.services(settings: firstSettings, capture: FirstUsePermissionProbe(), root: firstRoot)
        let second = self.services(settings: secondSettings, capture: FirstUsePermissionProbe(), root: secondRoot)
        addTeardownBlock { @MainActor in
            await first.shutdownForTermination()
            await second.shutdownForTermination()
            for root in [firstRoot, secondRoot] {
                if FileManager.default.fileExists(atPath: root.path) { try FileManager.default.removeItem(at: root) }
            }
        }
        XCTAssertFalse(first.asr.idleModelResidency === MeetingModelResidencyCoordinator.shared)
        XCTAssertFalse(first.asr.idleModelResidency === second.asr.idleModelResidency)
        let provider = FirstUseProvider()
        second.asr.modelProvidersForTesting[.gigaam] = provider
        await first.shutdownForTermination()
        XCTAssertEqual(first.asr.idleModelResidency?.phase, .terminating)
        XCTAssertEqual(second.asr.idleModelResidency?.phase, .normal)
        try await second.asr.ensureAsrReady()
        XCTAssertEqual(provider.installCount, 1)
        XCTAssertEqual(provider.prepareCount, 1)
        XCTAssertTrue(second.asr.isAsrReady)
        XCTAssertNil(second.asr.activeExclusiveActivity)
    }

    /// The simulator enforces no per-process memory limit and reports zero headroom, which
    /// must not read as exhaustion. A physical device keeps measuring it before preparation.
    func testGigaAMMeasuresProcessHeadroomOnlyOnPhysicalDevices() {
        let policy = GigaAMResourcePolicy.current
        #if targetEnvironment(simulator)
        XCTAssertNil(policy.availableProcessMemory)
        XCTAssertNotEqual(policy.gpuAdmissionReason, .memoryBudget)
        #else
        XCTAssertNotNil(policy.availableProcessMemory)
        #endif
    }

    func testMobileGigaAMAdmissionIsBackgroundSafeBeforeAnySceneTransition() {
        let policy = GigaAMResourcePolicy.current
        XCTAssertTrue(policy.requiresBackgroundExecution)
        XCTAssertEqual(policy.gpuAdmissionReason, .backgroundExecution)
        XCTAssertEqual(policy.defaultCPUReason, .backgroundExecution)
        XCTAssertEqual(policy.preferredDownload.fingerprint, GigaAMModelCatalog.downloadableModel.fingerprint)
    }

    func testGigaAMLibraryMetadataUsesMobileCPUCopyInBothLanguages() {
        let descriptions = [GigaAMModelCatalog.downloadableModel.libraryMetadata,
                            GigaAMModelCatalog.coreMLModel.libraryMetadata]
        for (language, processor, background, ratings) in [
            (PichiInterfaceLanguage.english, "CPU for background recording", "in the background", "not measured accuracy"),
            (.russian, "CPU для записи в фоне", "в фоне", "не измеренной точностью")
        ] {
            for metadata in descriptions {
                XCTAssertEqual(AppLocalization.text(metadata.processor, language: language, bundle: .main), processor)
                let explanation = AppLocalization.text(
                    metadata.performanceExplanation,
                    language: language,
                    bundle: .main
                )
                XCTAssertTrue(explanation.contains("CPU"))
                XCTAssertTrue(explanation.contains(background))
                XCTAssertTrue(explanation.contains(ratings), "Library scores must not become measured accuracy claims")
                XCTAssertFalse(explanation.contains("GPU"), "Mobile metadata must not promise accelerator execution")
            }
        }
    }

    func testNativeGigaAMProviderKeepsCPUThroughRepeatedAdmittedPCM() async throws {
        guard let path = ProcessInfo.processInfo.environment["PICHI_GIGAAM_Q8_MODEL_DIR"] else {
            throw XCTSkip("Set a verified local Q8 GGUF path for native mobile provider execution.")
        }
        let (_, defaults, _) = try self.settings()
        let store = PichiGigaAMModelStore(directory: URL(fileURLWithPath: path), preferences: defaults, environment: [:])
        let provider = PichiGigaAMProvider(modelStore: store)
        let lease = UUID()
        try provider.beginAdmittedTranscription(leaseID: lease)
        addTeardownBlock { @MainActor in
            await provider.endAdmittedTranscription(leaseID: lease)
            await provider.unloadModel()
        }
        try await provider.prepare()
        XCTAssertEqual(provider.executionStatus?.backend, .cpu)
        let fingerprint = provider.loadedModelFingerprint
        for _ in 0..<2 {
            let transcript = try await provider.transcribeDetailed([Float](repeating: 0, count: 16_000))
            XCTAssertTrue(transcript.text.isEmpty)
            XCTAssertEqual(provider.executionStatus?.backend, .cpu)
            XCTAssertEqual(provider.loadedModelFingerprint, fingerprint)
            XCTAssertTrue(provider.isReady)
        }
    }

    /// Setup renders preparation errors through the catalog. The vendor text is the key,
    /// so the Russian interface must not fall back to the English GigaAM message.
    func testACancelledActionShowsNoAlert() {
        XCTAssertNil(MobileMeetingRoot.alertText(for: CancellationError()))
        XCTAssertEqual(MobileMeetingRoot.alertText(for: MeetingOwnerVoiceCaptureError.interrupted),
                       MeetingOwnerVoiceCaptureError.interrupted.localizedDescription)
    }

    func testRecordingSettingsFollowConnectedMicrophones() throws {
        XCTAssertTrue(MobileMeetingRoot.listsMicrophones(.recording))
        XCTAssertTrue(MobileMeetingRoot.listsMicrophones(.participants))
        XCTAssertFalse(MobileMeetingRoot.listsMicrophones(.models))
        XCTAssertFalse(MobileMeetingRoot.listsMicrophones(nil))
        func note(_ reason: AVAudioSession.RouteChangeReason) -> Notification {
            Notification(name: AVAudioSession.routeChangeNotification, userInfo: [AVAudioSessionRouteChangeReasonKey: reason.rawValue])
        }
        XCTAssertTrue(MobileMeetingRoot.changesMicrophones(note(.newDeviceAvailable)))
        XCTAssertTrue(MobileMeetingRoot.changesMicrophones(note(.oldDeviceUnavailable)))
        XCTAssertFalse(MobileMeetingRoot.changesMicrophones(note(.categoryChange)), "Listing microphones changes the category itself")

        XCTAssertNil(MobileRecordingSettings.disconnectedMicrophone(saved: "", connected: []))
        XCTAssertEqual(MobileRecordingSettings.disconnectedMicrophone(saved: "synthetic-headset", connected: []), "synthetic-headset")
    }

    func testWhisperDownloadErrorsAreInTheInterfaceLanguage() {
        for code in [NSURLErrorNotConnectedToInternet, NSURLErrorTimedOut, NSURLErrorCannotFindHost, NSURLErrorBadServerResponse] {
            let error = NSError(domain: NSURLErrorDomain, code: code)
            XCTAssertNotEqual(WhisperProvider.downloadFailureMessage(error, modelName: "Tiny", language: .russian),
                              WhisperProvider.downloadFailureMessage(error, modelName: "Tiny", language: .english))
        }
        XCTAssertEqual(WhisperProvider.downloadFailureMessage(NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet),
            modelName: "Tiny", language: .russian), "Нет подключения к интернету. Подключитесь к нему, чтобы загрузить Tiny.")
    }

    func testFirstDownloadWithoutSpaceDoesNotTalkAboutAnInstalledModel() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        do {
            _ = try await ParakeetArchiveDownloader.ensurePresent(descriptor: ParakeetSpeechModelCatalog.mini, in: directory,
                transport: { _, _ in XCTFail("Space is checked before the network"); throw CancellationError() },
                capacityReader: { _ in 0 })
            XCTFail("There is no space")
        } catch {
            XCTAssertEqual(error.localizedDescription, AppLocalization.text(
                "There is not enough free disk space to download this voice model. Free some space and try again."))
        }
    }

    func testDataCleanupModelHasTimeToArriveOnASlowConnection() {
        let configuration = PichiStagedModelDirectory.downloadConfiguration()
        XCTAssertEqual(configuration.timeoutIntervalForResource, 3600)
        XCTAssertEqual(configuration.timeoutIntervalForRequest, 60, "A stalled connection still ends soon")
    }

    func testGigaAMMemoryErrorResolvesThroughTheInterfaceCatalog() {
        let message = GigaAMError.memoryBudgetExceeded.localizedDescription
        XCTAssertEqual(AppLocalization.text(message, language: .russian, bundle: .main),
            "Для этого экспорта GigaAM недостаточно доступной памяти. Закройте другие приложения и повторите попытку.")
        XCTAssertEqual(AppLocalization.text(message, language: .english, bundle: .main), message)
    }

    func testModelChangeDuringConfigurationLookupDoesNotPrepareEitherModel() async throws {
        let (settings, _, name) = try self.settings()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        defer { try? FileManager.default.removeItem(at: root) }
        let entered = FirstUsePreparationSignal()
        let release = FirstUsePreparationSignal()
        let original = FirstUseProvider()
        let replacement = FirstUseProvider()
        let capture = FirstUsePermissionProbe()
        let services = AppServices(store: MeetingSessionStore(rootDirectory: root), capture: capture, settings: settings,
            meetingModelResidency: MeetingModelResidencyCoordinator(),
            microphoneResolver: { _ in entered.open(); try await release.wait(); return .init(captureDeviceID: "synthetic", displayName: "Synthetic microphone") })
        services.asr.modelProvidersForTesting[.gigaam] = original
        services.asr.modelProvidersForTesting[.whisperTiny] = replacement
        let configuration = Task { try await services.meetingSessionCoordinator.defaultConfiguration(mode: .inRoom, title: "Synthetic") }
        do {
            try await entered.wait()
            settings.selectedSpeechModel = .whisperTiny
            release.open()
            do { _ = try await configuration.value; XCTFail("The model used for the draft language must stay fixed") } catch is CancellationError { }
        } catch { release.open(); configuration.cancel(); _ = try? await configuration.value; throw error }
        XCTAssertEqual(settings.selectedSpeechModel, .whisperTiny)
        XCTAssertEqual(original.prepareCount, 0)
        XCTAssertEqual(replacement.prepareCount, 0)
        await self.assertCapture(capture)
    }

    /// Without saved audio nothing could recognize the recording later, so Start installs the model first.
    func testFirstRecordingInstallsAndPreparesDefaultBeforePermissionOrCapture() async throws {
        let (settings, _, name) = try self.settings()
        settings.meetingSaveAudio = false
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        defer { try? FileManager.default.removeItem(at: root) }
        let provider = FirstUseProvider()
        let capture = FirstUsePermissionProbe {
            XCTAssertEqual(provider.installCount, 1)
            XCTAssertEqual(provider.prepareCount, 1)
            XCTAssertTrue(provider.installed)
            XCTAssertFalse(provider.isReady, "Prepared ASR residency must be released before capture admission")
            XCTAssertEqual(provider.releaseCount, 1)
        }
        let services = self.services(settings: settings, capture: capture, root: root)
        services.asr.modelProvidersForTesting[.gigaam] = provider
        let configuration = try await self.configuration(services)
        XCTAssertEqual(configuration.languageCode, "ru")
        do { _ = try await services.meetingSessionCoordinator.startRecording(configuration: configuration); XCTFail("Permission probe must end the test before microphone capture") }
        catch is FirstUsePermissionProbe.PermissionReached { }
        await self.assertCapture(capture, permissions: 1)
        XCTAssertNil(services.asr.activeExclusiveActivity)
        XCTAssertFalse(services.asr.hasActiveModelPreparation)
        let sessions = try await services.meetingStore.loadAll()
        XCTAssertTrue(sessions.isEmpty)
        XCTAssertTrue(services.meetingSessionCoordinator.isQuiescent)
    }

    func testInstalledExplicitModelIsPreparedWithoutInstallingOrChangingChoice() async throws {
        let (settings, _, name) = try self.settings()
        settings.selectedSpeechModel = .whisperTiny
        settings.interfaceLanguage = .russian
        settings.meetingSaveAudio = false
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        defer { try? FileManager.default.removeItem(at: root) }
        let provider = FirstUseProvider(installed: true)
        let capture = FirstUsePermissionProbe {
            XCTAssertEqual(provider.installCount, 0)
            XCTAssertEqual(provider.prepareCount, 1)
        }
        let services = self.services(settings: settings, capture: capture, root: root)
        services.asr.modelProvidersForTesting[.whisperTiny] = provider
        let configuration = try await self.configuration(services)
        do { _ = try await services.meetingSessionCoordinator.startRecording(configuration: configuration); XCTFail("Expected permission probe") }
        catch is FirstUsePermissionProbe.PermissionReached { }
        XCTAssertEqual(settings.selectedSpeechModel, .whisperTiny)
        XCTAssertEqual(provider.releaseCount, 1)
        await self.assertCapture(capture, permissions: 1)
    }

    func testCancelledInstallationJoinsProviderCleanupBeforeAllowingNewModelOperation() async throws {
        let (settings, _, name) = try self.settings()
        settings.meetingSaveAudio = false
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        defer { try? FileManager.default.removeItem(at: root) }
        let provider = FirstUseProvider(blocked: true)
        let capture = FirstUsePermissionProbe()
        let services = self.services(settings: settings, capture: capture, root: root)
        services.asr.modelProvidersForTesting[.gigaam] = provider
        let configuration = try await self.configuration(services)
        let start = Task { try await services.meetingSessionCoordinator.startRecording(configuration: configuration) }
        do {
            try await provider.entered.wait()
            start.cancel()
            XCTAssertNotNil(services.asr.activeExclusiveActivity)
            XCTAssertTrue(services.asr.hasActiveModelPreparation)
            XCTAssertEqual(provider.releaseCount, 0)
            do { try await services.asr.downloadModel(.gigaam); XCTFail("Cancelled provider still owns preparation until joined") } catch { }
            provider.release.open()
            do { _ = try await start.value; XCTFail("Cancelled start cannot continue to permissions") } catch is CancellationError { }
        } catch { provider.release.open(); start.cancel(); _ = try? await start.value; throw error }
        XCTAssertEqual(provider.prepareCount, 1)
        XCTAssertEqual(provider.releaseCount, 1)
        XCTAssertFalse(provider.isReady)
        await self.assertCapture(capture)
        XCTAssertNil(services.asr.activeExclusiveActivity)
        XCTAssertFalse(services.asr.hasActiveModelPreparation)
        let sessions = try await services.meetingStore.loadAll()
        XCTAssertTrue(sessions.isEmpty)
        XCTAssertTrue(services.meetingSessionCoordinator.isQuiescent)
    }

    func testSelectionChangedDuringInstallationDoesNotPrepareReplacementOrAdmitCapture() async throws {
        let (settings, _, name) = try self.settings()
        settings.meetingSaveAudio = false
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        defer { try? FileManager.default.removeItem(at: root) }
        let original = FirstUseProvider(blocked: true)
        let replacement = FirstUseProvider()
        let capture = FirstUsePermissionProbe()
        let services = self.services(settings: settings, capture: capture, root: root)
        services.asr.modelProvidersForTesting[.gigaam] = original
        services.asr.modelProvidersForTesting[.whisperTiny] = replacement
        let configuration = try await self.configuration(services)
        let start = Task { try await services.meetingSessionCoordinator.startRecording(configuration: configuration) }
        do {
            try await original.entered.wait()
            settings.selectedSpeechModel = .whisperTiny
            original.release.open()
            do { _ = try await start.value; XCTFail("Prepared model cannot be replaced by mutable settings") } catch is CancellationError { }
        } catch { original.release.open(); start.cancel(); _ = try? await start.value; throw error }
        XCTAssertEqual(settings.selectedSpeechModel, .whisperTiny)
        XCTAssertEqual(original.prepareCount, 1)
        XCTAssertEqual(original.releaseCount, 1)
        XCTAssertEqual(replacement.prepareCount, 0)
        await self.assertCapture(capture)
        XCTAssertNil(services.asr.activeExclusiveActivity)
        let sessions = try await services.meetingStore.loadAll()
        XCTAssertTrue(sessions.isEmpty)
    }

    func testActivatingInstalledModelPersistsSelectionAndBackendAcrossInterfaceChange() async throws {
        let (settings, defaults, _) = try self.settings()
        let service = ASRService(meetingModelResidency: MeetingModelResidencyCoordinator(), settings: settings)
        let provider = FirstUseProvider(installed: true)
        service.modelProvidersForTesting[.whisperTiny] = provider
        try await service.activateModel(.whisperTiny)
        XCTAssertEqual(settings.selectedSpeechModel, .whisperTiny)
        XCTAssertEqual(settings.meetingTranscriptionBackendID, .whisperTiny)
        settings.interfaceLanguage = .english
        XCTAssertEqual(SettingsStore(defaults: defaults).selectedSpeechModel, .whisperTiny)
        XCTAssertFalse(service.isAsrReady, "Activation selects the model; recording preparation owns readiness")
        XCTAssertEqual(provider.prepareCount, 0)
        XCTAssertNil(service.activeExclusiveActivity)
        await service.shutdownForTermination()
    }

    func testCancelledActivationJoinsPreviousUnloadWithoutPublishingNewSelection() async throws {
        let (settings, _, _) = try self.settings()
        let service = ASRService(meetingModelResidency: MeetingModelResidencyCoordinator(), settings: settings)
        let original = FirstUseProvider(installed: true)
        let replacement = FirstUseProvider(installed: true)
        service.modelProvidersForTesting[.gigaam] = original
        service.modelProvidersForTesting[.whisperTiny] = replacement
        try await service.ensureAsrReady()
        XCTAssertTrue(service.isAsrReady)
        original.blocksUnload = true
        let activation = Task { try await service.activateModel(.whisperTiny) }
        do {
            try await original.unloadEntered.wait()
            activation.cancel()
            XCTAssertEqual(settings.selectedSpeechModel, .gigaam)
            XCTAssertFalse(service.isAsrReady)
            XCTAssertNotNil(service.activeExclusiveActivity)
            original.unloadRelease.open()
            do { try await activation.value; XCTFail("Cancelled activation cannot publish another model") } catch is CancellationError { }
        } catch { original.unloadRelease.open(); activation.cancel(); _ = try? await activation.value; throw error }
        XCTAssertEqual(settings.selectedSpeechModel, .gigaam)
        XCTAssertEqual(original.releaseCount, 1)
        XCTAssertEqual(replacement.prepareCount, 0)
        XCTAssertNil(service.activeExclusiveActivity)
        await service.shutdownForTermination()
    }

    func testEnsureReadyInstallsOnceAndTerminationJoinsItsResidentCleanup() async throws {
        let (settings, _, _) = try self.settings()
        let service = ASRService(meetingModelResidency: MeetingModelResidencyCoordinator(), settings: settings)
        let provider = FirstUseProvider()
        service.modelProvidersForTesting[.gigaam] = provider
        try await service.ensureAsrReady()
        XCTAssertEqual(provider.installCount, 1)
        XCTAssertEqual(provider.prepareCount, 1)
        XCTAssertTrue(service.isAsrReady)
        XCTAssertTrue(service.fileTranscriptionProvider.isReady)
        XCTAssertNil(service.activeExclusiveActivity)
        await service.shutdownForTermination()
        XCTAssertEqual(provider.releaseCount, 1)
        XCTAssertFalse(service.isAsrReady)
        do { try await service.ensureAsrReady(); XCTFail("Termination closes further model preparation") }
        catch { XCTAssertEqual(error as? MeetingModelResidencyError, .terminating) }
    }

    func testReadinessCannotPublishAProviderAfterSelectionChangesDuringPreparation() async throws {
        let (settings, _, _) = try self.settings()
        let service = ASRService(meetingModelResidency: MeetingModelResidencyCoordinator(), settings: settings)
        let provider = FirstUseProvider(blocked: true)
        service.modelProvidersForTesting[.gigaam] = provider
        let readiness = Task { try await service.ensureAsrReady() }
        do {
            try await provider.entered.wait()
            settings.selectedSpeechModel = .whisperTiny
            provider.release.open()
            do { try await readiness.value; XCTFail("Readiness must match its frozen selection") } catch is CancellationError { }
        } catch { provider.release.open(); readiness.cancel(); _ = try? await readiness.value; throw error }
        XCTAssertEqual(provider.prepareCount, 1)
        XCTAssertEqual(provider.releaseCount, 1)
        XCTAssertFalse(service.isAsrReady)
        XCTAssertEqual(settings.selectedSpeechModel, .whisperTiny)
        XCTAssertNil(service.activeExclusiveActivity)
        await service.shutdownForTermination()
    }

    func testReadinessRestoresThroughTheExistingExactMeetingGrant() async throws {
        let (settings, _, _) = try self.settings()
        let service = ASRService(meetingModelResidency: MeetingModelResidencyCoordinator(), settings: settings)
        let provider = FirstUseProvider(installed: true)
        service.modelProvidersForTesting[.gigaam] = provider
        try await service.ensureAsrReady()
        let lease = try service.acquireExclusiveActivity(.meeting)
        try await service.withMeetingModelResidency(attemptID: UUID()) {
            XCTAssertFalse(service.isAsrReady)
        }
        XCTAssertTrue(service.isAsrReady)
        XCTAssertEqual(provider.prepareCount, 2)
        XCTAssertEqual(provider.installCount, 0)
        XCTAssertEqual(provider.releaseCount, 1)
        XCTAssertEqual(service.activeExclusiveActivity, .meeting)
        await service.completeMeetingAudioHandback(lease)
        await service.shutdownForTermination()
    }

    func testInstallationFailureLeavesNoCaptureAndReleasesPreparation() async throws {
        let (settings, _, name) = try self.settings()
        // This case exercises strict admission. Retained capture intentionally survives a speech-preparation failure.
        settings.meetingSaveAudio = false
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        defer { try? FileManager.default.removeItem(at: root) }
        let provider = FirstUseProvider(failing: true)
        let capture = FirstUsePermissionProbe()
        let services = self.services(settings: settings, capture: capture, root: root)
        services.asr.modelProvidersForTesting[.gigaam] = provider
        let configuration = try await self.configuration(services)
        do { _ = try await services.meetingSessionCoordinator.startRecording(configuration: configuration); XCTFail("Expected provider failure") }
        catch is FirstUseProvider.TransportFailure { }
        XCTAssertEqual(provider.releaseCount, 1)
        await self.assertCapture(capture)
        XCTAssertNil(services.asr.activeExclusiveActivity)
        XCTAssertFalse(services.asr.hasActiveModelPreparation)
        let sessions = try await services.meetingStore.loadAll()
        XCTAssertTrue(sessions.isEmpty)
        XCTAssertTrue(services.meetingSessionCoordinator.isQuiescent)
    }

    /// Retained audio is authoritative: a failed optional model installation defers speech and admission
    /// proceeds to the permission preflight, while the failed preparation still releases everything it owned.
    func testInstallationFailureDefersSpeechAndRetainedAdmissionReachesPermissions() async throws {
        let (settings, _, name) = try self.settings()
        settings.meetingSaveAudio = true
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        defer { try? FileManager.default.removeItem(at: root) }
        let provider = FirstUseProvider(failing: true)
        let capture = FirstUsePermissionProbe()
        let services = self.services(settings: settings, capture: capture, root: root)
        services.asr.modelProvidersForTesting[.gigaam] = provider
        var configuration = try await self.configuration(services)
        XCTAssertEqual(configuration.audioStorageMode, .retainedFiles)
        // Recognition after Stop. A recording that streams does not install anything at Start, see below.
        configuration.speakerProcessingMode = nil
        do { _ = try await services.meetingSessionCoordinator.startRecording(configuration: configuration); XCTFail("The probe stops at permissions") }
        catch is FirstUsePermissionProbe.PermissionReached { }
        XCTAssertEqual(provider.prepareCount, 1)
        XCTAssertEqual(provider.releaseCount, 1)
        await self.assertCapture(capture, permissions: 1)
        XCTAssertNil(services.asr.activeExclusiveActivity)
        XCTAssertFalse(services.asr.hasActiveModelPreparation)
        let sessions = try await services.meetingStore.loadAll()
        XCTAssertTrue(sessions.isEmpty)
        XCTAssertTrue(services.meetingSessionCoordinator.isQuiescent)
    }

    /// Without speaker labels a recording streams too. With saved audio its missing model does not hold
    /// the microphone back: Start asks for the permission at once, downloads nothing and defers speech.
    func testFirstRecordingWithoutLabelsAsksForTheMicrophoneBeforeInstallingItsModel() async throws {
        let (settings, _, name) = try self.settings()
        settings.meetingSaveAudio = true
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        defer { try? FileManager.default.removeItem(at: root) }
        let provider = FirstUseProvider()
        let capture = FirstUsePermissionProbe()
        let services = self.services(settings: settings, capture: capture, root: root)
        services.asr.modelProvidersForTesting[.gigaam] = provider
        let configuration = try await self.configuration(services)
        XCTAssertEqual(configuration.audioStorageMode, .retainedFiles)
        XCTAssertEqual(configuration.effectiveSpeakerProcessingMode, .streaming)
        do { _ = try await services.meetingSessionCoordinator.startRecording(configuration: configuration); XCTFail("The probe stops at permissions") }
        catch is FirstUsePermissionProbe.PermissionReached { }
        XCTAssertEqual(provider.installCount, 0)
        XCTAssertEqual(provider.prepareCount, 0)
        await self.assertCapture(capture, permissions: 1)
        XCTAssertNil(services.asr.activeExclusiveActivity)
        XCTAssertFalse(services.asr.hasActiveModelPreparation)
        XCTAssertTrue(services.meetingSessionCoordinator.isQuiescent)
    }
}

@MainActor
private final class FirstUseProvider: TranscriptionProvider {
    struct TransportFailure: Error {}
    let name = "Synthetic first-use provider"
    var isAvailable: Bool { true }
    private(set) var isReady = false
    private(set) var installed: Bool
    private(set) var installCount = 0
    private(set) var prepareCount = 0
    private(set) var releaseCount = 0
    let entered = FirstUsePreparationSignal()
    let release = FirstUsePreparationSignal()
    let unloadEntered = FirstUsePreparationSignal()
    let unloadRelease = FirstUsePreparationSignal()
    var blocksUnload = false
    private let blocked: Bool
    private let failing: Bool
    init(installed: Bool = false, blocked: Bool = false, failing: Bool = false) {
        self.installed = installed; self.blocked = blocked; self.failing = failing
    }
    func prepare(progressHandler: ((ModelPreparationProgress) -> Void)?) async throws {
        prepareCount += 1
        entered.open()
        progressHandler?(.preparingDownload)
        if blocked { try await release.wait() }
        if failing { throw TransportFailure() }
        if !installed { installCount += 1; installed = true; progressHandler?(.downloading(1)) }
        isReady = true
        progressHandler?(.loading)
    }
    func modelsExistOnDisk() -> Bool { installed }
    func releaseResidency() async {
        releaseCount += 1
        unloadEntered.open()
        if blocksUnload { try? await unloadRelease.wait() }
        isReady = false
    }
    func clearCache() async throws { installed = false; isReady = false }
    func transcribe(_ samples: [Float]) async throws -> ASRTranscriptionResult { XCTFail("No audio inference in first-use admission tests"); throw TransportFailure() }
}

private actor FirstUsePermissionProbe: MeetingCaptureControlling {
    struct PermissionReached: Error {}
    private(set) var permissionCount = 0
    private(set) var captureCount = 0
    private let onPermission: @MainActor @Sendable () -> Void
    init(onPermission: @escaping @MainActor @Sendable () -> Void = {}) { self.onPermission = onPermission }
    func preflightPermissions() async throws { permissionCount += 1; await onPermission(); throw PermissionReached() }
    func start(session: MeetingSession, configuration: MeetingCaptureConfiguration, sessionDirectory: URL,
               eventHandler: @escaping @Sendable (MeetingCaptureEvent) -> Void,
               liveAudioHandler: (@Sendable (MeetingAudioTrackKind, CMSampleBuffer) -> Void)?) async throws -> MeetingCaptureStartResult {
        captureCount += 1
        throw PermissionReached()
    }
    func stop(sessionID: MeetingSessionID) async throws -> MeetingCaptureStopResult { throw PermissionReached() }
    func shutdownForTermination() async {}
}

@MainActor
private final class FirstUsePreparationSignal {
    private var opened = false
    private var waiter: CheckedContinuation<Void, Error>?
    private var deadline: Task<Void, Never>?
    func wait() async throws {
        if opened { return }
        try await withCheckedThrowingContinuation { continuation in
            waiter = continuation
            deadline = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .seconds(4)) } catch { return }
                self?.finish(.failure(FirstUseProvider.TransportFailure()))
            }
        }
    }
    func open() { opened = true; finish(.success(())) }
    private func finish(_ result: Result<Void, Error>) {
        let continuation = waiter; waiter = nil
        deadline?.cancel(); deadline = nil
        continuation?.resume(with: result)
    }
}
