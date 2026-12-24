@testable import FluidVoice_Debug
import AppKit
import SwiftUI
import XCTest

/// Pichi: windows and parts of pages that only show up for someone with a model, a provider, a meeting of today or a
/// month of dictations. They are opened here in the Russian interface and used as that person does.
extension PichiRussianPagesTests {
    /// The window behind "What the AI can do". Its examples are shown and tried in the language of the interface.
    func testTheReadyExamplesAreShownAndTriedInRussian() async throws {
        let asr = AppServices.shared.asr
        let earlier = (isReady: asr.isAsrReady, microphone: asr.micStatus)
        defer {
            asr.isAsrReady = earlier.isReady
            asr.micStatus = earlier.microphone
            DictationPromptTestCoordinator.shared.deactivate()
        }
        let page = "Ready examples"
        var setUps = 0
        try await self.withPage(width: 800, { self.examples(setUp: { setUps += 1 }) }, { host in
            await self.expect(AppBrand.text("Needs the Fluid Intelligence model on this Mac."), of: page, in: host)
            await host.press(AppBrand.text("Set up Fluid Intelligence"))
            XCTAssertEqual(setUps, 1)
        })

        let model = ReadyTextModel()
        defer { model.restore() }
        asr.isAsrReady = true
        asr.micStatus = .authorized
        let spoken = "Думаю, нам стоит, нам стоит завтра, эм, посмотреть план до встречи."
        var tried: [String] = []
        var answers: [Result<String, any Error>] = [.success("Посмотрим план завтра."), .success(" "), .failure(BusyModel())]
        let window = self.examples { text in
            tried.append(text)
            return try answers.removeFirst().get()
        }
        try await self.withPage(width: 800, { window }, { host in
            await self.expect("Ничего не вводится в другие приложения и не сохраняется.", of: page, in: host)
            for title in ["Исправления", "Списки", "Абзацы", "Повторы"] {
                AccessibilityTree.press(try XCTUnwrap(AccessibilityTree.controls(naming: title, under: host.view).first, title))
                await host.settle(timeout: 0.3)
                self.checkTexts(AccessibilityTree.texts(under: host.view), of: "\(page), \(title)")
            }
            await self.expect("«\(spoken)»", of: page, in: host)
            await self.expect("Думаю, нам стоит завтра посмотреть план до встречи.", of: page, in: host)
            for answer in ["Посмотрим план завтра.", "Модель не вернула текст. Попробуйте снова.", BusyModel.text] {
                await host.settle(timeout: 3) { AccessibilityTree.elements(labelled: "Запустить пример", under: host.view).first.flatMap(AccessibilityTree.isEnabled) == true }
                await host.press("Запустить пример")
                await self.expect(answer, of: page, in: host)
            }
            XCTAssertEqual(tried, [spoken, spoken, spoken], "The model gets the words that the window shows")
        })
    }

    private func examples(setUp: @escaping () -> Void = {}, run: @escaping (String) async throws -> String = { _ in "" }) -> some View {
        FluidIntelligenceDemoView(asr: AppServices.shared.asr, onStart: {}, onStop: {}, onCancel: {}, onSetup: setUp) { text, _ in
            try await run(text)
        }
    }

    /// The home page offers a model that suits the Mac. The states of its download come from the page's controller.
    func testRecommendationsHaveNoEnglishText() async throws {
        let registered = PrivateAIProviderFeature.shared
        let dismissals = PichiDefaultsSnapshot(.standard, keys: ["DashboardRecommendationDismissed.cleanup.Astra"])
        defer {
            dismissals.restore()
            PrivateAIProviderRegistry.feature = registered
        }
        PrivateAIProviderRegistry.feature = StandInTextModels(
            models: [StandInTextModels.model("Astra", languages: [], memoryGB: 1, isOffered: true)], recommendedID: "Astra"
        )
        let controller = DashboardRecommendationsController(asr: AppServices.shared.asr)
        let page = "Recommendations"
        try await self.withPage(width: 420, { DashboardRecommendationsView(asr: AppServices.shared.asr, controller: controller) }, { host in
            await self.expect("Astra", of: page, in: host)
            let astra = try XCTUnwrap(controller.recommendations.first { $0.modelID == "Astra" })
            let (end, ended) = AsyncStream.makeStream(of: Void.self)
            controller.operation.start(id: astra.id, prepare: {
                controller.operation.report("Downloading…", fraction: 0.4)
                for await _ in end { break }
                throw BusyModel()
            }, isCurrent: { true }, activate: {}, finished: {})
            await self.expect("Astra: ход выполнения", of: page, in: host)
            await self.expect("Загрузка…", of: page, in: host)
            ended.finish()
            await self.expect("Не удалось включить модель. \(BusyModel.text)", of: page, in: host)
            await host.press("Скрыть рекомендацию: Astra")
            XCTAssertFalse(controller.recommendations.contains(astra))
        })
    }

    /// The form knows the call of today and keeps the note when the mail app does not open.
    func testFeedbackAboutACallThatCannotBeSentHasNoEnglishText() async throws {
        let model = FeedbackFormModel(
            delivery: .email("team@example.invalid"), meetingPlatforms: [.init(id: "zoom", name: "Zoom")],
            loadRecentMeeting: { FeedbackMeetingContext(moduleID: "zoom", applicationName: "Zoom", mode: "onlineCall") },
            composeEmail: { _, _, _ in false }
        )
        model.message = "Не слышно собеседника."
        let page = "Feedback about a call"
        try await self.withPage(width: 716, { FeedbackView(model: model) }, { host in
            await self.expect("Заполнено по сегодняшней записи. Если неверно, выберите другую.", of: page, in: host)
            XCTAssertEqual(model.meetingPlatform, .module("zoom"))
            let calls = await self.checkMenu("Видеоконференция", of: page, in: host)
            XCTAssertEqual(calls.suffix(3), ["Не про встречу", "Zoom", "Другая ВКС"])
            await model.submit()
            await self.expect("Не удалось открыть почтовое приложение. Ваш черновик сохранён в этой форме.", of: page, in: host)
            XCTAssertEqual(model.message, "Не слышно собеседника.", "The note is not lost")
        })
    }

    func testStatisticsOfAMonthHaveNoEnglishText() async throws {
        let now = Date()
        let entries = (0..<20).map { day in
            TranscriptionHistoryEntry(timestamp: now.addingTimeInterval(-86_400 * Double(day)), rawText: "раз два три",
                                      processedText: "раз два три", appName: "Notes", windowTitle: "", wasAIProcessed: false)
        }
        let snapshot = try StatsSnapshot.build(entries: entries, now: now, calendar: .current)
        let page = "Statistics of a month"
        try await self.withPage(width: 900, { StatsActivityView(snapshot: snapshot) }, { host in
            await self.checkMenu("Период активности", of: page, in: host)
            let period = try XCTUnwrap(AccessibilityTree.menus(under: host.view).first { $0.name == "Период активности" })
            let frame = host.window.convertFromScreen(AccessibilityTree.frame(of: period.menu))
            host.chooseFromMenu(at: NSPoint(x: frame.midX, y: frame.midY)) { items in items.firstIndex { $0.title == "30 дней" } }
            await self.expect("День за днём · наведите курсор для подробностей", of: page, in: host)

            // The bar under the pointer tells its weekday. The chart stands right below its title.
            let heading = try XCTUnwrap(AccessibilityTree.plainTexts("Ваш недельный ритм", under: host.view).first)
            let title = host.window.convertFromScreen(AccessibilityTree.frame(of: heading))
            var isTold = false
            for x in stride(from: CGFloat(60), to: 300, by: 40) where !isTold {
                host.movePointer(to: NSPoint(x: title.minX + x, y: title.minY - 110))
                isTold = await host.settle(timeout: 0.5) {
                    AccessibilityTree.texts(under: host.view).contains { $0.contains("в среднем слов в день") }
                }
            }
            XCTAssertTrue(isTold, "No bar tells its average: \(AccessibilityTree.texts(under: host.view).sorted())")
            self.checkTexts(AccessibilityTree.texts(under: host.view), of: page)
        })
    }

    func testSmallWindowsHaveNoEnglishText() async throws {
        let content = StatsShareContent(
            totalWords: 48_000, timeSavedMinutes: 620, currentStreak: 12, totalTranscriptions: 1_900, keystrokesSaved: 250_000,
            aiPolishRate: 70, talkingWordsPerMinute: 130, biggestDayWords: 2_400, longestDictationWords: 410, activity: (0..<30).map { $0 * 20 }
        )
        try await self.checkPage("Statistics to share", contains: "Покажите свою статистику", width: 700) { StatsShareSheet(content: content, close: {}) }
        try await self.checkPage("Shortcut keys", contains: "Правая ⌥ или пробел", width: 400) {
            VStack(spacing: 20) {
                OnboardingShortcutKeycaps(shortcuts: ["Right ⌥", "Space"], isPressed: true, isListening: true)
                OnboardingShortcutKeycaps(shortcuts: [], isPressed: false, isListening: false)
            }
        }
    }

    /// The wizard that learns a word: its advice beside the recording, and the words before saving.
    func testTheWordWizardHasNoEnglishText() async throws {
        func wizard(_ step: DictionaryWordWizardStep) -> some View {
            DictionaryWordWizard(
                word: .constant("Ёлкина"), step: step, count: 2, heard: "ёлкина", variants: ["ёлкина", "елкина"], busy: false,
                recording: false, processing: false, starting: false, error: nil, voiceSupported: true, alreadyCorrect: false,
                savedWord: "", onContinue: {}, onRecord: {}, onSave: {}, onBack: {}, onNewWord: {}, onManual: {}, onPracticeMore: {},
                attempts: ["ёлкина", "елкина"]
            )
        }
        for (step, advice) in [(DictionaryWordWizardStep.recording, "Произнесите только слово"), (.review, "Хотите добавить ещё один пример?")] {
            try await self.withPage(width: 900, { wizard(step) }, { host in
                await host.settle(timeout: 5) { !AccessibilityTree.controls(naming: "Подсказки", under: host.view).isEmpty }
                if let tips = AccessibilityTree.controls(naming: "Подсказки", under: host.view).first { AccessibilityTree.press(tips) }
                await self.expect(advice, of: "Word wizard, \(step)", in: host)
            })
        }
    }

    /// The picker says which models it leaves out for the language of the person, and why it suggests one.
    func testThePickerTellsWhichCleanupModelsKnowRussian() async throws {
        let registered = PrivateAIProviderFeature.shared
        defer { PrivateAIProviderRegistry.feature = registered }
        PrivateAIProviderRegistry.feature = StandInTextModels(
            models: [StandInTextModels.model("Astra", languages: ["en"]), StandInTextModels.model("Vela", languages: ["ru", "en"])], recommendedID: "Vela"
        )
        try await self.withPage(width: 1000, { self.models(.cleanupPicker) }, { host in
            await self.expect("Astra не поддерживает русский.", of: "Cleanup models", in: host)
            await self.expect("Рекомендуем: поддерживает русский и подходит вашему Mac.", of: "Cleanup models", in: host)
        })
    }

    func testEditModeOnAMacWithoutAModelForItAsksForAProvider() async throws {
        let registered = PrivateAIProviderFeature.shared
        let provider = PichiKeptSettings(\.rewriteModeSelectedProviderID)
        defer {
            PrivateAIProviderRegistry.feature = registered
            provider.restore()
        }
        PrivateAIProviderRegistry.feature = StandInTextModels(models: [StandInTextModels.model("Vela", languages: ["ru"])])
        SettingsStore.shared.rewriteModeSelectedProviderID = PrivateAIProviderFeature.shared.providerID
        try await self.checkPage("Edit Mode without a model", contains: "Выберите ИИ-провайдера для режима редактирования.") {
            self.models(.editMode)
        }
    }

    /// Each model brings facts of its own: its languages, the memory it needs, a faster mode.
    func testTheFactsOfEverySpeechModelHaveNoEnglishText() async throws {
        let names = SettingsStore.SpeechModel.availableModels.map { AppLocalization.text($0.humanReadableName, language: .russian, bundle: .main) }
        try await self.withPage(width: 1000, { self.models(.speechPicker) }, { host in
            await self.expect("Процессор", of: "Speech models", in: host)
            var read = 0
            for name in names {
                guard let row = AccessibilityTree.controls(naming: name, under: host.view).first else { continue }
                AccessibilityTree.press(row)
                await host.settle(timeout: 0.4)
                self.checkTexts(AccessibilityTree.texts(under: host.view), of: "Speech models, \(name)")
                read += 1
            }
            XCTAssertGreaterThan(read, 2, "The picker lists the models for Russian")
        })
    }

    /// A service that needs more than a key, and a server that answers without a model.
    func testTheFormOfAProviderHasNoEnglishText() async throws {
        URLProtocol.registerClass(ServerWithoutModels.self)
        defer { URLProtocol.unregisterClass(ServerWithoutModels.self) }
        let providers = AIEnhancementSettingsViewModel(settings: .shared, menuBarManager: self.menuBar, promptTest: .shared)
        providers.onAppear()
        try await self.withPage(width: 760, { AddProviderSheet(viewModel: providers) { _, _ in EmptyView() } }, { host in
            await host.press("Yandex AI Studio, API-ключ")
            await self.expect("Идентификатор каталога", of: "Form of a cloud provider", in: host)
            await self.expect("Инструкция по настройке", of: "Form of a cloud provider", in: host)
            await host.press("Назад")

            await host.press("Свой провайдер, Ваш сервис или сервер")
            // macOS 27 keeps the example of a field as text with a font.
            @MainActor func addressField() -> NSTextField? {
                host.descendants(NSTextField.self).first { ($0.placeholderAttributedString?.string ?? $0.placeholderString) == "https://your-server.com/v1" }
            }
            await host.settle(timeout: 5) { addressField() != nil }
            let address = try XCTUnwrap(addressField())
            try host.type("http://localhost/without-models/v1", into: address)
            await host.settle(timeout: 3) { AccessibilityTree.elements(labelled: "Загрузить модели", under: host.view).first.flatMap(AccessibilityTree.isEnabled) == true }
            await host.press("Загрузить модели")
            await self.expect(
                "Сервер не вернул модели. Загрузите модель на сервере и повторите попытку или введите её идентификатор через «+».",
                of: "Form of an own provider", in: host
            )
            await host.press("Отмена")
        })
    }

    /// The parts of Settings that need an own style, an output device, a model that reads the screen or a permission.
    func testSettingsOfAUsedMacHaveNoEnglishText() async throws {
        let asr = AppServices.shared.asr
        let microphone = asr.micStatus
        let learning = PichiKeptSettings(\.automaticDictionaryLearningEnabled)
        let styles = OwnStyles()
        let directory = PichiMeetingUIFixtures.temporaryDirectory("PichiRussianPagesTests")
        defer {
            asr.micStatus = microphone
            learning.restore()
            styles.restore()
            try? FileManager.default.removeItem(at: directory)
        }
        let settings = SettingsStore.shared
        settings.setDictationPromptSelection(.profile(styles.letters.id), for: .primary)
        let coordinator = try PichiMeetingUICoordinators.make(store: MeetingSessionStore(rootDirectory: directory))
        let outputs = ["Колонки", "Наушники"].enumerated().map { index, name in
            AudioDevice.Device(id: AudioObjectID(900_000 + index), uid: "test-output-\(index)", name: name, hasInput: false, hasOutput: true)
        }
        try await self.withPage(width: Self.settingsWidth, { self.settings(.audio, coordinator: coordinator, outputs: outputs) }, { host in
            await host.press("Обновить")
            let offered = await self.checkMenu("Устройство вывода", of: "Settings, audio", in: host)
            XCTAssertEqual(offered.suffix(2), ["Колонки", "Наушники"])
        })
        try await self.checkPage("Settings, shortcut of an own style", contains: "Письма", width: Self.settingsWidth) {
            self.settings(.shortcuts, coordinator: coordinator)
        }
        try await self.checkPage("Settings, a model that reads the screen", contains: "Контекст активного окна", width: Self.settingsWidth) {
            self.settings(.experimental, coordinator: coordinator)
        }
        asr.micStatus = .denied
        settings.automaticDictionaryLearningEnabled = true
        try await self.withPage(width: Self.settingsWidth, { self.settings(.dictation, coordinator: coordinator) }, { host in
            await self.expect("Доступ к микрофону выключен", of: "Settings, no microphone", in: host)
            await host.press("Учиться на моих исправлениях")
            await host.settle(timeout: 2) { !settings.automaticDictionaryLearningEnabled }
            XCTAssertFalse(settings.automaticDictionaryLearningEnabled)
        })
    }

    /// A sheet starts in the language of the process, which is the old one until the next launch after a change of language.
    func testTheStorySharesASlideInTheInterfaceLanguage() async throws {
        let story = PichiInterfaceLanguageOverride.run(.russian) { PichiYearReviewFixture.story() }
        let slide = PichiYearReviewFixture.slide(story[1])
        try await self.withPage(width: 1000, { ReviewStage(slide: slide, position: 1, total: story.count, close: {}, navigate: { _ in }) }, { host in
            await host.press("Поделиться")
            let window = await host.openedWindow()
            let sheet = try XCTUnwrap(window?.contentView, "A slide can be shared")
            await host.settle(timeout: 10) { AccessibilityTree.texts(under: sheet).contains("Сохранить PNG…") }
            let texts = AccessibilityTree.texts(under: sheet)
            XCTAssertTrue(texts.isSuperset(of: ["Готово", "Скопировать изображение", "Сохранить PNG…"]), "\(texts.sorted())")
            self.checkTexts(texts, of: "Year in Review, sharing a slide")
            AccessibilityTree.press(try XCTUnwrap(AccessibilityTree.elements(labelled: "Готово", under: sheet).first))
            await host.settle(timeout: 5) { host.window.attachedSheet == nil }
        })
    }
}

/// A model that works on something else, told in the words of the interface.
private struct BusyModel: LocalizedError {
    static let text = "Модель занята другой задачей."
    var errorDescription: String? { Self.text }
}

/// Answers for one invented address as a server that has no model, so the test needs neither a network nor a provider.
private nonisolated final class ServerWithoutModels: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { request.url?.path.contains("/without-models/") == true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = self.request.url,
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"]) else { return }
        self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        self.client?.urlProtocol(self, didLoad: Data(#"{"object":"list","data":[]}"#.utf8))
        self.client?.urlProtocolDidFinishLoading(self)
    }
}
