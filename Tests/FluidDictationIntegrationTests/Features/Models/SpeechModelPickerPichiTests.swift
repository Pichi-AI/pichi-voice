@testable import FluidVoice_Debug
import SwiftUI
import XCTest

/// Pichi: the parent's model picker knows downloads only. Pichi's own engine can also come from a folder and says
/// what it runs on, so the picker has to show both.
@MainActor
final class SpeechModelPickerPichiTests: XCTestCase {
    private var guest: PichiMeetingGuestProfile?
    private var host: PichiMeetingUIHost?
    private var selected: SettingsStore.SpeechModel?

    override func setUp() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        self.guest = try PichiMeetingGuestProfile(composingAccount: true)
        self.selected = SettingsStore.shared.selectedSpeechModel
        SettingsStore.shared.selectedSpeechModel = .gigaam
    }

    override func tearDown() async throws {
        self.host?.close()
        if let selected { SettingsStore.shared.selectedSpeechModel = selected }
        self.guest?.restore()
    }

    private static let memoryBytes: UInt64 = 16 * 1024 * 1024 * 1024

    private func openPicker(_ speech: VoiceEngineSettingsViewModel, width: CGFloat = 1000, preview: SettingsStore.SpeechModel? = nil) -> PichiMeetingUIHost {
        let host = PichiMeetingUIHost(
            SpeechModelPicker(viewModel: speech, settings: .shared, memoryBytes: Self.memoryBytes, preview: preview) { EmptyView() }
                .environmentObject(AppServices.shared)
                .environment(\.locale, PichiInterfaceLanguage.russian.locale),
            size: NSSize(width: width, height: 900)
        )
        self.host = host
        return host
    }

    private func shows(_ text: String, in host: PichiMeetingUIHost) -> Bool {
        AccessibilityTree.texts(under: host.view).contains { $0.contains(text) }
    }

    func testIndicPreviewShowsTheWritingSystemWithoutSwitchingTheActiveModel() async throws {
        try XCTSkipUnless(SettingsStore.SpeechModel.availableModels.contains(.indic), "Indic needs a supported Mac")
        await PichiInterfaceLanguageOverride.run(.russian) {
            let speech = VoiceEngineSettingsViewModel(settings: .shared, appServices: .shared)
            let saved = VoiceEngineLanguageCatalog.binding(for: .indic, settings: .shared)
            speech.providerFilter = .bodhan
            XCTAssertEqual(speech.filteredSpeechModels, [.indic])
            speech.providerFilter = .saluteDevices
            let host = self.openPicker(speech, preview: .indic)
            let title = AppLocalization.text("Writing system")
            XCTAssertNotEqual(title, "Writing system")
            let visible = await host.settle(timeout: 5) {
                let texts = AccessibilityTree.texts(under: host.view)
                return texts.contains(title) && texts.contains(SettingsStore.shared.selectedIndicScript.title)
            }
            XCTAssertTrue(visible, "The preview shows the writing system even after filtering for another provider")
            XCTAssertTrue(self.shows("Built with Indic-Transcribe from Bodhan AI / AI4Bharat.", in: host))
            XCTAssertEqual(speech.providerFilter, .all)
            XCTAssertEqual(SettingsStore.shared.selectedSpeechModel, .gigaam)
            XCTAssertEqual(VoiceEngineLanguageCatalog.binding(for: .indic, settings: .shared), saved)
            XCTAssertNil(speech.downloadingModel)
        }
    }

    func testPichisEngineTellsItsHardwareAndTheSourceOfItsFiles() async throws {
        try await PichiInterfaceLanguageOverride.run(.russian) {
            let host = self.openPicker(VoiceEngineSettingsViewModel(settings: .shared, appServices: .shared))
            for fact in ["Процессор", "Память", "Источник модели"] {
                let isShown = await host.settle(timeout: 3) { self.shows(fact, in: host) }
                XCTAssertTrue(isShown, "The picker does not tell: \(fact)")
            }
            XCTAssertEqual(AccessibilityTree.elements(labelled: "Другие варианты модели", under: host.view).count, 1,
                           "The folder import is one menu away from the source")
        }
    }

    /// An engine that had to leave the graphics processor says where it works now, and why.
    func testThePickerTellsWhereAModelRunsAndWhy() async throws {
        let asr = AppServices.shared.asr
        let earlier = (engines: asr.modelProvidersForTesting, isReady: asr.isAsrReady)
        addTeardownBlock { @MainActor in
            asr.resetTranscriptionProvider()
            let deadline = Date().addingTimeInterval(5)
            while asr.activeExclusiveActivity != nil, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
            asr.modelProvidersForTesting = earlier.engines
            asr.isAsrReady = earlier.isReady
        }
        asr.modelProvidersForTesting[.gigaam] = SlowedEngine()
        _ = try await asr.transcribeSamplesForAPI([Float](repeating: 0, count: 16_000))
        await PichiInterfaceLanguageOverride.run(.russian) {
            let host = self.openPicker(VoiceEngineSettingsViewModel(settings: .shared, appServices: .shared))
            for fact in ["Где выполняется", "Резервный CPU: GPU-экспорт не прошёл проверку."] {
                let isShown = await host.settle(timeout: 3) { self.shows(fact, in: host) }
                XCTAssertTrue(isShown, "The picker does not tell: \(fact)")
            }
        }
    }

    /// On the page of a window at its default size, 716 points, the Russian title and filters have just enough room
    /// for one line. An even split of that room cut the captions to "Этот…" and "Пор…".
    func testTheHeadLineShowsItsWordsWhole() async throws {
        try await PichiInterfaceLanguageOverride.run(.russian) {
            let captions = [AppLocalization.format("This Mac: %@ ·", ModelPickerFormat.memory(Self.memoryBytes) ?? ""), "Порядок:"]
            let menus = ["Провайдер", "Порядок"]
            var whole: [String: CGFloat] = [:]
            // The first page has room to spare, so its words are whole. The last two put the filters on a second line.
            for width in [1400, 1000, 716, 690, 600] as [CGFloat] {
                let host = self.openPicker(VoiceEngineSettingsViewModel(settings: .shared, appServices: .shared), width: width)
                let isShown = await host.settle(timeout: 3) {
                    captions.allSatisfy { !AccessibilityTree.plainTexts($0, under: host.view).isEmpty }
                        && menus.allSatisfy { !AccessibilityTree.elements(labelled: $0, under: host.view).isEmpty }
                }
                XCTAssertTrue(isShown, "Not all words of the head line are shown at \(width)")
                for words in captions + menus {
                    let found = captions.contains(words) ? AccessibilityTree.plainTexts(words, under: host.view)
                        : AccessibilityTree.elements(labelled: words, under: host.view)
                    guard let element = found.first else { continue }
                    let room = AccessibilityTree.frame(of: element).width
                    XCTAssertGreaterThan(room, 20, "\(words) has no place at \(width)")
                    XCTAssertEqual(room, whole[words, default: room], accuracy: 0.5, "\(words) is cut at \(width)")
                    if whole[words] == nil { whole[words] = room }
                }
                host.close()
            }
        }
    }

    /// Setup offers two sizes of Whisper; the list offers every model this Mac can run.
    func testTheListOffersEveryAvailableModel() {
        let available = SettingsStore.SpeechModel.availableModels
        let content = SpeechModelPickerContent(languageID: "ru", memoryBytes: 16 * 1024 * 1024 * 1024, activeModel: .gigaam)
        XCTAssertEqual(Set(content.models), Set(available), "Missing: \(available.filter { !content.models.contains($0) }.map(\.rawValue))")
        let sizes = available.filter(\.isWhisperModel)
        XCTAssertGreaterThan(sizes.count, 2)
        for model in sizes {
            XCTAssertEqual(VoiceEngineLanguageCatalog.languages(supportedBy: model).map(\.id),
                           VoiceEngineLanguageCatalog.languages(supportedBy: .whisperSmall).map(\.id), model.rawValue)
        }
    }

    /// The files of a model go only after a yes, and the question names the model.
    func testRemovingAModelAsksFirst() async throws {
        let model = SettingsStore.SpeechModel.whisperTiny
        let folder = AppBrand.cachesDirectory.appendingPathComponent("WhisperModels", isDirectory: true)
        let file = folder.appendingPathComponent(try XCTUnwrap(model.whisperModelFile))
        guard !FileManager.default.fileExists(atPath: file.path) else { return XCTFail("The test home already has this model") }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // As long as the real file and empty, which takes no room on the disk.
        XCTAssertTrue(FileManager.default.createFile(atPath: file.path, contents: nil))
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: UInt64(model.expectedDownloadBytes))
        try handle.close()
        let installations = SpeechModelInstallationSnapshot.shared
        defer {
            try? FileManager.default.removeItem(at: file)
            installations.refresh()
        }
        SettingsStore.shared.selectedSpeechModel = model
        installations.refresh()
        try await PichiInterfaceLanguageOverride.run(.russian) {
            let host = self.openPicker(VoiceEngineSettingsViewModel(settings: .shared, appServices: .shared))
            let isInstalled = await host.settle(timeout: 5) { installations.installedIDs.contains(model.id) }
            XCTAssertTrue(isInstalled, "The file counts as the installed model")
            await host.press("Удалить…")
            let opened = await host.presentedSheet(timeout: 5)
            let question = try XCTUnwrap(opened, "Removing asks first")
            let texts = AccessibilityTree.texts(under: try XCTUnwrap(question.contentView))
            XCTAssertTrue(texts.contains("Файлы модели \(AppLocalization.text(model.humanReadableName)) будут удалены с этого Mac."), "\(texts.sorted())")
            try XCTUnwrap(PichiMeetingUIHost.alertButtons(in: question).first { $0.keyEquivalent == "\u{1b}" }).performClick(nil)
            await host.settle(timeout: 5) { host.window.attachedSheet == nil }
            XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), "Cancel keeps the files")
            XCTAssertNil(AppServices.shared.asr.deletingModelID)
        }
    }

    func testAFolderImportTakesTheFooterAndStopsOnCancel() async throws {
        try await PichiInterfaceLanguageOverride.run(.russian) {
            let speech = VoiceEngineSettingsViewModel(settings: .shared, appServices: .shared)
            let host = self.openPicker(speech)
            var wasCancelled = false
            speech.performModelSourceOperation(.gigaam, restoringDefault: false) {
                do {
                    try await Task.sleep(for: .seconds(60))
                } catch {
                    wasCancelled = true
                    throw error
                }
            }
            let isShown = await host.settle(timeout: 3) { self.shows("Импортируем…", in: host) }
            XCTAssertTrue(isShown, "The footer tells about the import")
            XCTAssertFalse(self.shows("Сейчас занята другая модель", in: host), "This model is the busy one")
            XCTAssertTrue(speech.areSpeechModelActionsBlocked, "Nothing else may change the files meanwhile")

            AccessibilityTree.press(try XCTUnwrap(AccessibilityTree.elements(labelled: "Отмена", under: host.view).first))
            let isOver = await host.settle(timeout: 3) { !speech.isImportingModel && !self.shows("Импортируем…", in: host) }
            XCTAssertTrue(isOver, "Cancel ends the import and gives the footer back")
            XCTAssertTrue(wasCancelled, "The copying itself stops")
        }
    }
}

/// An engine that computes nothing and reports that the graphics processor failed it.
private final class SlowedEngine: TranscriptionProvider {
    let name = "Slowed engine"
    let isAvailable = true
    private(set) var isReady = false
    let executionStatus: TranscriptionExecutionStatus? = .init(backend: .cpu, fallbackReason: "CPU fallback: the GPU export failed validation.")

    func modelsExistOnDisk() -> Bool { true }
    func prepare(progressHandler _: ((ModelPreparationProgress) -> Void)?) async throws { self.isReady = true }
    func transcribe(_: [Float]) async throws -> ASRTranscriptionResult { ASRTranscriptionResult(text: "", confidence: 0) }
    func releaseResidency() async { self.isReady = false }
}
