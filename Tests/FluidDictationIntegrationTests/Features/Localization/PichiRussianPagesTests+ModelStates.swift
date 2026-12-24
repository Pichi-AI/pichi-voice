@testable import FluidVoice_Debug
import AppKit
import SwiftUI
import XCTest

/// Pichi: the model pages have words that only a download, a missing model or a question brings up. The states are
/// set here as the services set them, and the page has to follow them in the Russian interface.
extension PichiRussianPagesTests {
    func testModelPagesTellTheStepOfADownload() async throws {
        let asr = AppServices.shared.asr
        let earlier = (model: asr.downloadingModelId, phase: asr.modelPreparationPhase, progress: asr.downloadProgress)
        defer {
            asr.downloadingModelId = earlier.model
            asr.modelPreparationPhase = earlier.phase
            asr.downloadProgress = earlier.progress
        }
        let model = SettingsStore.SpeechModel.gigaam
        let name = AppLocalization.text(model.humanReadableName, language: .russian, bundle: .main)
        asr.downloadingModelId = model.id
        let steps: [(phase: ModelPreparationPhase, progress: Double?, picker: String, card: String)] = [
            (.preparingDownload, nil, "Начинаем загрузку…", "Загружаем \(name)"),
            (.downloading, nil, "Загрузка…", "Загружаем \(name)"),
            (.downloading, 0.42, "Загрузка… 42%", "Загружаем \(name) · 42%"),
            (.optimizing, nil, "Настройка… Это может занять минуту.", "Настраиваем \(name)…"),
        ]
        for section in [ModelsSection.speechPicker, .overview] {
            try await self.withPage(width: 1000, { self.models(section) }, { host in
                for step in steps {
                    asr.modelPreparationPhase = step.phase
                    asr.downloadProgress = step.progress
                    let expected = section == .overview ? step.card : step.picker
                    await self.expect(expected, of: "Models, \(section)", in: host)
                }
            })
        }
    }

    func testModelPagesTellThatTheModelInUseIsNotReady() async throws {
        let asr = AppServices.shared.asr
        let earlier = (isReady: asr.isAsrReady, isLoading: asr.isLoadingModel, phase: asr.modelPreparationPhase)
        defer {
            asr.isAsrReady = earlier.isReady
            asr.isLoadingModel = earlier.isLoading
            asr.modelPreparationPhase = earlier.phase
        }
        asr.isAsrReady = false
        asr.isLoadingModel = true
        asr.modelPreparationPhase = .loading
        for (section, text) in [(ModelsSection.speechPicker, "Отменить подготовку"), (.overview, "Подготавливаем…")] {
            try await self.withPage(width: 1000, { self.models(section) }, { host in
                await self.expect(text, of: "Models, \(section)", in: host)
            })
        }
    }

    func testTheNotesOfTheModelCardsHaveNoEnglishText() async throws {
        let notes = [
            ("О модели распознавания", "Записывает то, что вы говорите"), ("О модели обработки", "Превращает речь в аккуратный текст"),
            ("Об облачных провайдерах ИИ", "Подключите свой ИИ"), ("О стилях обработки", "Выберите, как будет звучать текст"),
            ("О режиме редактирования", "Скажите, как изменить текст"),
        ]
        try await self.withPage(width: 1000, { self.models(.overview) }, { host in
            for (button, heading) in notes {
                try await host.withPopUp(of: button, showing: heading) { note -> Bool? in
                    self.checkTexts(AccessibilityTree.texts(under: note), of: button)
                    return true
                }
                // The same button closes its note.
                await host.press(button)
                await host.settle(timeout: 2) { host.popUp == nil }
            }
        })
    }

    /// Models that list their languages and not Russian: the page says so and offers to write to us with a ready text.
    func testAModelWithoutRussianAsksForFeedbackInRussian() async throws {
        let registered = PrivateAIProviderFeature.shared
        defer { PrivateAIProviderRegistry.feature = registered }
        PrivateAIProviderRegistry.feature = StandInTextModels(models: [
            StandInTextModels.model("Astra", languages: ["en"]), StandInTextModels.model("Vela", languages: ["en", "de"]),
        ])
        var drafts: [FeedbackDraft] = []
        try await self.withPage(width: 1000, { self.models(.cleanupPicker) { drafts.append($0) } }, { host in
            await self.expect("Ни одна модель обработки не указывает поддержку языка: русский", of: "Models, no Russian", in: host)
            await host.press("Отправить отзыв")
            let speech = AppLocalization.text(SettingsStore.shared.selectedSpeechModel.humanReadableName)
            XCTAssertEqual(drafts.first?.message, """
            Хочу, чтобы обработка лучше работала с языком: русский.
            Модель обработки: Astra
            Модель распознавания: \(speech)
            """)
            XCTAssertEqual(drafts.first?.includeDetails, true)
        })
    }

    func testABuildWithoutATextModelSaysSo() async throws {
        let registered = PrivateAIProviderFeature.shared
        defer { PrivateAIProviderRegistry.feature = registered }
        PrivateAIProviderRegistry.feature = StandInTextModels(models: [])
        try await self.checkPage("Models, no text model", contains: "Нет в этой сборке") { self.models(.overview) }
    }

    func models(_ section: ModelsSection, openFeedback: @escaping (FeedbackDraft) -> Void = { _ in }) -> some View {
        ModelsScreen(
            appServices: AppServices.shared, menuBarManager: self.menuBar, section: .constant(section),
            cleanupStyleToReveal: .constant(nil), activeShortcutRecordingTarget: .constant(nil),
            shortcutRecordingMessage: .constant(nil), openFeedback: openFeedback
        )
    }

    /// Waits until the page says this, alone or as one part of a control's value.
    func expect(_ text: String, of page: String, in host: PichiMeetingUIHost, file: StaticString = #filePath, line: UInt = #line) async {
        let isShown = await host.settle(timeout: 5) {
            AccessibilityTree.texts(under: host.view).contains { $0 == text || $0.hasSuffix(", \(text)") }
        }
        XCTAssertTrue(isShown, "\(page) does not say \(text) but \(AccessibilityTree.texts(under: host.view).sorted())", file: file, line: line)
        self.checkTexts(AccessibilityTree.texts(under: host.view), of: page, file: file, line: line)
    }
}
