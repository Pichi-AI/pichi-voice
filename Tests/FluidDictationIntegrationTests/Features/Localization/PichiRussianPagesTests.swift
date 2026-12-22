@testable import FluidVoice_Debug
import AppKit
import SwiftUI
import XCTest

/// Pichi: the parent writes its pages in English only, so every page it adds can bring a text that Pichi shows
/// untranslated. Each page is drawn in the Russian interface and read the way an assistive app reads it.
@MainActor
final class PichiRussianPagesTests: XCTestCase {
    private var guest: PichiMeetingGuestProfile!

    override func setUp() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        self.guest = try PichiMeetingGuestProfile(composingAccount: true)
    }

    override func tearDown() async throws {
        self.guest.restore()
    }

    func testModelPagesHaveNoEnglishText() async throws {
        let sections: [(ModelsSection, String)] = [
            (.overview, "Модель распознавания"), (.speechPicker, "Модель распознавания"), (.cleanupPicker, "Модель обработки"),
            (.cleanupManagement, "Управление моделями обработки"), (.cloudProviders, "Облачные провайдеры ИИ"),
            (.cleanupStyles, "Стили обработки"), (.editMode, "Режим редактирования"),
        ]
        for (section, expected) in sections {
            try await self.checkPage("Models, \(section)", contains: expected) {
                ModelsScreen(
                    appServices: AppServices.shared, menuBarManager: MenuBarManager(), section: .constant(section),
                    cleanupStyleToReveal: .constant(nil), activeShortcutRecordingTarget: .constant(nil),
                    shortcutRecordingMessage: .constant(nil), openFeedback: { _ in }
                )
            }
        }
    }

    func testSettingsPagesHaveNoEnglishText() async throws {
        for section in SettingsSection.allCases where section != .fluidMeet {
            try await self.checkPage("Settings, \(section)") { self.settings(section) }
        }
    }

    func testOtherPagesHaveNoEnglishText() async throws {
        try await self.checkPage("History", contains: "История") { TranscriptionHistoryView() }
        try await self.checkPage("Statistics") { StatsView() }
        try await self.checkPage("Feedback") { FeedbackView() }
        try await self.checkPage("Dictionary") { CustomDictionaryView(revealTarget: .constant(nil)) }
    }

    /// S1 Mini is another maker's model, so its page does not announce the parent's coming ones.
    func testCleanupPageAnnouncesNoModelsOfAnotherMaker() async throws {
        let texts = try await self.texts {
            ModelsScreen(
                appServices: AppServices.shared, menuBarManager: MenuBarManager(), section: .constant(.cleanupPicker),
                cleanupStyleToReveal: .constant(nil), activeShortcutRecordingTarget: .constant(nil),
                shortcutRecordingMessage: .constant(nil), openFeedback: { _ in }
            )
        }
        XCTAssertTrue(texts.contains { $0.contains("S1") }, "The page lists the model this app cleans text with")
        for title in PrivateAIUpcomingModel.allCases.map(\.title) {
            XCTAssertFalse(texts.contains { $0.contains(title) }, "The page announces \(title)")
        }
    }

    /// Names that are the same in every language.
    private static let names: Set<String> = {
        var names: Set<String> = []
        for model in SettingsStore.SpeechModel.allCases {
            names.formUnion([model.humanReadableName, model.displayName, model.brandName, model.rawValue])
        }
        names.formUnion(PrivateAIModelRegistry.modelIDs().compactMap { PrivateAIModelRegistry.model(id: $0)?.displayName })
        names.formUnion(SpeechProviderFilter.allCases.map(\.displayName))
        names.formUnion([PrivateAIProviderFeature.displayName, AppBrand.appName, AppBrand.meetingName])
        return names
    }()

    private func checkPage(_ page: String, contains expected: String? = nil, @ViewBuilder _ content: () -> some View,
                           file: StaticString = #filePath, line: UInt = #line) async throws {
        let texts = try await self.texts(content)
        XCTAssertTrue(texts.contains(where: Self.isRussian), "\(page) shows no text at all", file: file, line: line)
        if let expected {
            XCTAssertTrue(texts.contains { $0.localizedCaseInsensitiveContains(expected) }, "\(page) lacks \(expected)", file: file, line: line)
        }
        let english = PichiInterfaceLanguageOverride.run(.russian) { texts.filter(Self.isUntranslated).sorted() }
        XCTAssertEqual(english, [], "\(page) shows English text in the Russian interface", file: file, line: line)
    }

    /// What the page says in the Russian interface.
    private func texts(@ViewBuilder _ content: () -> some View) async throws -> Set<String> {
        try await PichiInterfaceLanguageOverride.run(.russian) {
            let size = NSSize(width: 1000, height: 1600)
            let view = NSHostingView(rootView: AnyView(
                content()
                    .frame(width: size.width, height: size.height)
                    .appTheme(.light)
                    .environmentObject(AppServices.shared)
                    .environment(\.locale, PichiInterfaceLanguage.russian.locale)
            ))
            view.frame = NSRect(origin: .zero, size: size)
            let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -10_000, y: -10_000), size: size),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = view
            window.orderFrontRegardless()
            defer {
                window.contentView = nil
                window.close()
            }
            var texts: Set<String> = []
            let deadline = Date().addingTimeInterval(3)
            repeat {
                view.layoutSubtreeIfNeeded()
                view.displayIfNeeded()
                try await Task.sleep(for: .milliseconds(50))
                texts = AccessibilityTree.texts(under: view)
            } while Date() < deadline && !texts.contains(where: Self.isRussian)
            // Rows that wait for a background read appear a moment later.
            try await Task.sleep(for: .milliseconds(300))
            view.layoutSubtreeIfNeeded()
            return texts.union(AccessibilityTree.texts(under: view))
        }
    }

    private static func isRussian(_ text: String) -> Bool {
        text.unicodeScalars.contains { ("а"..."я").contains($0) || ("А"..."Я").contains($0) || $0 == "ё" || $0 == "Ё" }
    }

    /// An English text that has a Russian translation, or an English phrase that nobody translated.
    private static func isUntranslated(_ text: String) -> Bool {
        guard !self.isRussian(text), !self.names.contains(text) else { return false }
        if AppLocalization.text(text, language: .russian, bundle: .main) != AppLocalization.text(text, language: .english, bundle: .main) { return true }
        let words = text.split { !$0.isLetter }.filter { $0.count > 2 && $0.allSatisfy(\.isASCII) }
        let known = Set(self.names.flatMap { $0.split { !$0.isLetter }.map(String.init) })
        return words.filter { !known.contains(String($0)) }.count > 1 && !text.contains("/") && !text.contains("@")
    }

    private func settings(_ section: SettingsSection) -> some View {
        let settings = SettingsStore.shared
        return SettingsView(
            selectedSection: section, searchResults: [], searchScrollRequest: 0,
            meetingSettingsEditor: { AnyView(EmptyView()) },
            microphonePreferenceCoordinator: AppServices.shared.microphonePreferenceCoordinator,
            appear: .constant(true), visualizerNoiseThreshold: .constant(settings.visualizerNoiseThreshold),
            selectedInputUID: .constant(""), selectedOutputUID: .constant(""),
            inputDevices: .constant([]), outputDevices: .constant([]), accessibilityEnabled: .constant(true),
            primaryDictationShortcuts: .constant(settings.primaryDictationShortcuts),
            activeShortcutRecordingTarget: .constant(nil), shortcutRecordingMessage: .constant(nil),
            commandModeShortcut: .constant(nil), rewriteShortcut: .constant(settings.promptModeHotkeyShortcut),
            cancelRecordingShortcut: .constant(nil), pasteLastTranscriptionShortcut: .constant(nil),
            commandModeShortcutEnabled: .constant(true), rewriteShortcutEnabled: .constant(true),
            pasteLastTranscriptionShortcutEnabled: .constant(true), hotkeyMode: .constant(.toggle),
            enableStreamingPreview: .constant(true), copyToClipboard: .constant(false),
            hotkeyManager: nil, menuBarManager: MenuBarManager(), startRecording: {}, refreshDevices: {},
            openAccessibilitySettings: {}, restartApp: {}, revealAppInFinder: {}, openApplicationsFolder: {}
        )
    }
}
