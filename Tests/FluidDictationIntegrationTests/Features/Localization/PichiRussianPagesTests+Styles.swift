@testable import FluidVoice_Debug
import AppKit
import SwiftUI
import XCTest

/// Pichi: the page of the cleanup styles shows most of its words only to someone who has a model, an AI provider,
/// a prompt and a rule for an app. All four are there in these tests, and what the page opens is read too.
extension PichiRussianPagesTests {
    func testStylesPageOfAPersonWithOwnPromptsHasNoEnglishText() async throws {
        let styles = OwnStyles()
        defer { styles.restore() }
        let notices: [(name: String, selection: SettingsStore.DictationPromptSelection, text: String)] = [
            ("another prompt", .default, "Для вашего сочетания диктовки выбрано другое: Внешний, обычный."),
            ("own prompt", .profile(styles.letters.id), "Для вашего сочетания диктовки выбрано другое: Письма."),
            ("cleanup off", .off, "Для вашего сочетания диктовки обработка выключена."),
        ]
        for notice in notices {
            SettingsStore.shared.setDictationPromptSelection(notice.selection, for: .primary)
            try await self.checkPage("Styles, \(notice.name)", contains: notice.text) { self.stylesPage(self.stylesModel()) }
        }
        for text in ["Промпт без названия", "OpenAI · Нужна настройка"] {
            try await self.checkPage("Styles, own prompts", contains: text, pressing: "Свои инструкции, для опытных") {
                self.stylesPage(self.stylesModel())
            }
        }
        // The two cards of the mail tab tell the letter they would write.
        try await self.checkPage("Styles, email", contains: "Хочу коротко рассказать, как дела.", pressing: "Почта") { self.stylesPage(self.stylesModel()) }
    }

    func testRulesForAppsHaveNoEnglishText() async throws {
        let styles = OwnStyles()
        defer { styles.restore() }
        SettingsStore.shared.setPromptRoutingScope(.selectedAppsOnly, for: .dictate)
        let model = self.stylesModel()
        try await self.withPage(width: 760, { self.stylesPage(model) }, { host in
            await host.press("Свои инструкции, для опытных")
            await host.press("Правила для приложений, Только приложения из списка, 1 приложение")
            await self.checkMenu("Где применяются свои стили", of: "Rules for apps", in: host)
            let styleMenu = await self.checkMenu("Стиль обработки текста для Заметки", of: "Rules for apps", in: host)
            XCTAssertEqual(styleMenu, ["Внешний, обычный", "Письма", "Стиль без названия", "Добавить стиль…"])
            // The rest of this menu are the apps that run on this Mac.
            let apps = try XCTUnwrap(AccessibilityTree.menus(under: host.view).first { $0.name == "Добавить приложение" })
            let frame = host.window.convertFromScreen(AccessibilityTree.frame(of: apps.menu))
            XCTAssertEqual(host.chooseFromMenu(at: NSPoint(x: frame.midX, y: frame.midY))?.last, "Выбрать приложение…")
            self.checkTexts(AccessibilityTree.texts(under: host.view), of: "Rules for apps")

            // Taking the rule away leaves an empty list, not the page of someone who never had one.
            await host.press("Удалить правило для приложения Заметки")
            await host.settle(timeout: 2) { model.appPromptBindings.isEmpty }
            XCTAssertEqual(SettingsStore.shared.appPromptBindings, [])
        })
    }

    func testPromptEditorHasNoEnglishText() async throws {
        let styles = OwnStyles()
        defer { styles.restore() }
        let model = self.stylesModel()
        let forms: [(title: String, open: () -> Void)] = [
            ("Изменить Внешний, обычный", { model.openDefaultPromptViewer(for: .dictate) }),
            ("Добавить промпт", { model.openNewPromptEditor(prefillMode: .dictate) }),
            ("Изменить стиль", { model.openEditor(for: styles.letters) }),
            ("Сочетание клавиш: Умный", { model.openPrivateAIPromptEditor() }),
        ]
        try await self.withPage(width: 760, { self.stylesPage(model) }, { host in
            for form in forms {
                form.open()
                let opened = await host.openedWindow()
                let sheet = try XCTUnwrap(opened, "\(form.title) opens")
                let view = try XCTUnwrap(sheet.contentView)
                await host.settle(timeout: 5) { AccessibilityTree.texts(under: view).contains(form.title) }
                let texts = AccessibilityTree.texts(under: view)
                XCTAssertTrue(texts.contains(form.title), "\(form.title) is not among \(texts.filter(Self.isRussian).sorted())")
                // The instructions are what the person wrote, or the default prompt, which is in English for the model.
                self.checkTexts(texts.subtracting([model.draftPromptText]), of: form.title)
                if model.promptEditorMode?.isPrivateAI == false {
                    let providers = await self.checkMenu("ИИ-провайдер", of: form.title, in: host, sheet: sheet)
                    XCTAssertEqual(providers, ["Ollama"], "\(form.title) offers the provider that is set up")
                }
                if form.title == "Изменить стиль" {
                    // A style can be tried right there, and it can have a shortcut of its own.
                    AccessibilityTree.press(try XCTUnwrap(AccessibilityTree.elements(labelled: "Добавить сочетание", under: view).first))
                    AccessibilityTree.press(try XCTUnwrap(AccessibilityTree.switches(under: view).last))
                    await host.settle(timeout: 3) { AccessibilityTree.texts(under: view).contains("Обработанный текст") }
                    XCTAssertTrue(model.promptTest.isActive)
                    let trial = AccessibilityTree.texts(under: view)
                    XCTAssertTrue(trial.isSuperset(of: ["Распознанный текст", "Обработанный текст"]), "\(trial.sorted())")
                    self.checkTexts(trial.subtracting([model.draftPromptText]), of: "Trying a style")
                    model.promptTest.deactivate()
                }
                model.closePromptEditor()
                await host.settle(timeout: 5) { host.window.attachedSheet == nil && host.popUp == nil }
            }
        })
    }

    func checkTexts(_ texts: Set<String>, of page: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(texts.filter(Self.isUntranslated).sorted(), [], "\(page) shows English text in the Russian interface", file: file, line: line)
    }

    private func stylesModel() -> AIEnhancementSettingsViewModel {
        let model = AIEnhancementSettingsViewModel(settings: .shared, menuBarManager: self.menuBar, promptTest: DictationPromptTestCoordinator())
        model.onAppear()
        return model
    }

    private func stylesPage(_ model: AIEnhancementSettingsViewModel) -> some View {
        AIEnhancementSettingsView(
            content: .cleanupStyles, viewModel: model, privateAIController: PrivateAISettingsController(viewModel: model),
            settings: .shared, promptTest: model.promptTest, theme: AppTheme.light,
            activeShortcutRecordingTarget: .constant(nil), shortcutRecordingMessage: .constant(nil)
        )
        .padding(20)
    }
}

/// A person with an on-device model, a local AI provider, two prompts of their own, one of them without a name, and
/// a rule for one app.
@MainActor
struct OwnStyles {
    let letters = SettingsStore.DictationPromptProfile(name: "Письма", prompt: "Сделай из этого письмо.")
    private let model = ReadyTextModel()
    private let earlier = PichiKeptSettings(
        \.dictationPromptProfiles, \.appPromptBindings, \.dictationPromptConfigurations, \.dictationPromptRoutingScope,
        \.selectedDictationPromptID, \.isDictationPromptOff, \.promptModeSelectedPromptID, \.isSecondaryDictationPromptOff,
        \.selectedProviderID, \.availableModelsByProvider, \.selectedModelByProvider, \.verifiedProviderFingerprints
    )

    init() {
        let settings = SettingsStore.shared
        let nameless = SettingsStore.DictationPromptProfile(name: "", prompt: "Убери повторы.")
        settings.verifiedProviderFingerprints = ["ollama": DictationAIPostProcessingGate.providerFingerprint(
            baseURL: ModelRepository.shared.defaultBaseURL(for: "ollama"), apiKey: settings.providerAPIKeys["ollama"] ?? ""
        ) ?? ""]
        settings.availableModelsByProvider["ollama"] = ["llama3.2"]
        settings.selectedModelByProvider["ollama"] = "llama3.2"
        settings.selectedProviderID = "ollama"
        settings.dictationPromptProfiles = [self.letters, nameless]
        settings.dictationPromptConfigurations = [:]
        settings.setDictationPromptConfiguration(.init(providerID: "openai"), for: .profile(nameless.id))
        settings.appPromptBindings = [.init(mode: .dictate, appBundleID: "com.example.notes", appName: "Заметки", promptID: self.letters.id)]
        settings.dictationPromptRoutingScope = .allApps
        settings.setDictationPromptSelection(.privateAI, for: .primary)
    }

    func restore() {
        self.earlier.restore()
        self.model.restore()
    }
}
