@testable import FluidVoice_Debug
import AppKit
import SwiftUI
import XCTest

/// Pichi: the parent writes its pages in English only, so every page it adds can bring a text that Pichi shows
/// untranslated. Each page is drawn in the Russian interface, as wide as in a window of the default size, and read
/// the way an assistive app reads it. Its picture in both appearances stays with the test's result, so the pages can
/// be looked at without starting the app. The lists hold ten rows: what repeats on each of them is not seen on one.
/// `xcrun xcresulttool export attachments --path <tests.xcresult> --output-path <folder>`
@MainActor
final class PichiRussianPagesTests: XCTestCase {
    /// What the sidebar leaves for a page, and for a page of the settings sheet over the same window.
    private static let pageWidth = 1000 - MainSidebarLayout.expandedWidth - 2 * MainWindowChrome.margin
    static let settingsWidth = FluidPopupLayout(windowContentSize: CGSize(width: 1000, height: 700)).width
        - SettingsPopupLayout.sidebarWidth

    private var guest: PichiMeetingGuestProfile!
    private var selected: SettingsStore.SpeechModel!
    private var seasonalThemeEnabled = true
    private(set) var menuBar: MenuBarManager!

    override func setUp() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        self.guest = try PichiMeetingGuestProfile(composingAccount: true)
        // The model a Russian speaker is offered. With another one the meeting page fetches its speaker model.
        // Static localization snapshots must not depend on today's date or render animated replica layers.
        self.seasonalThemeEnabled = SettingsStore.shared.seasonalThemeEnabled
        SettingsStore.shared.seasonalThemeEnabled = false
        self.selected = SettingsStore.shared.selectedSpeechModel
        SettingsStore.shared.selectedSpeechModel = .gigaam
        self.menuBar = MenuBarManager()
    }

    override func tearDown() async throws {
        self.menuBar = nil
        SettingsStore.shared.seasonalThemeEnabled = self.seasonalThemeEnabled
        SettingsStore.shared.selectedSpeechModel = self.selected
        self.guest.restore()
    }

    func testHomeHasNoEnglishText() async throws {
        let sessions = Self.meetings()
        let history = MeetingHistorySnapshot { [sessions.finished, sessions.interrupted] + sessions.earlier }
        try await self.withDictations {
            try await self.checkPage("Home", contains: "Планёрка") {
                DashboardView(
                    asr: AppServices.shared.asr, meetingHistory: history, selectedSidebarItem: .constant(.welcome),
                    requestedMeetingRoute: .constant(nil), accessibilityEnabled: true, openAccessibilitySettings: {},
                    openFluidIntelligenceDemo: {}, openShortcutSettings: {}
                )
            }
        }
    }

    func testModelPagesHaveNoEnglishText() async throws {
        let sections: [(ModelsSection, String)] = [
            (.overview, "Модель распознавания"), (.speechPicker, "Модель распознавания"), (.cleanupPicker, "Модель обработки"),
            (.cleanupManagement, "Управление моделями обработки"), (.cloudProviders, "Облачные провайдеры ИИ"),
            (.cleanupStyles, "Выберите, как обрабатывать диктовку"), (.editMode, "Редактирование"),
        ]
        for (section, expected) in sections {
            try await self.checkPage("Models, \(section)", contains: expected) {
                ModelsScreen(
                    appServices: AppServices.shared, menuBarManager: self.menuBar, section: .constant(section),
                    cleanupStyleToReveal: .constant(nil), activeShortcutRecordingTarget: .constant(nil),
                    shortcutRecordingMessage: .constant(nil), openFeedback: { _ in }
                )
            }
        }
    }

    func testSettingsPagesHaveNoEnglishText() async throws {
        let directory = PichiMeetingUIFixtures.temporaryDirectory("PichiRussianPagesTests")
        defer { try? FileManager.default.removeItem(at: directory) }
        let coordinator = try PichiMeetingUICoordinators.make(store: MeetingSessionStore(rootDirectory: directory))
        for section in SettingsSection.allCases {
            try await self.checkPage("Settings, \(section)", width: Self.settingsWidth) {
                self.settings(section, coordinator: coordinator)
            }
        }
    }

    func testRestrictedMicrophoneExplainsPolicyWithoutOfferingSettings() async throws {
        let directory = PichiMeetingUIFixtures.temporaryDirectory("PichiRussianPagesTests")
        defer { try? FileManager.default.removeItem(at: directory) }
        let coordinator = try PichiMeetingUICoordinators.make(store: MeetingSessionStore(rootDirectory: directory))
        let service = AppServices.shared.asr
        let original = service.micStatus
        defer { service.micStatus = original }
        service.micStatus = .restricted
        let expected = AppLocalization.text("Microphone access is restricted by system policy.", language: .russian, bundle: .main)
        let values = try await self.texts(of: "Restricted microphone", width: Self.settingsWidth, until: expected) {
            self.settings(.dictation, coordinator: coordinator)
        }
        XCTAssertTrue(values.contains { $0.contains(expected) })
        for label in ["Open Settings", "Grant Access", "To turn it on:"] {
            let translated = AppLocalization.text(label, language: .russian, bundle: .main)
            XCTAssertFalse(values.contains(translated), label)
        }
    }

    func testOtherPagesHaveNoEnglishText() async throws {
        try await self.withDictations {
            try await self.checkPage("History", contains: "Отчёт отправлю") { TranscriptionHistoryView() }
            try await self.checkPage("Statistics") { StatsView(playingYear: .constant(nil)) }
        }
        try await self.checkPage("Feedback") { FeedbackView() }
        try await self.withWords {
            try await self.checkPage("Dictionary", contains: "Ёлкина") { CustomDictionaryView(revealTarget: .constant(nil)) }
        }
        try await self.checkPage("Command Mode") {
            CommandModeView(service: CommandModeService(), isActive: true, onClose: {})
        }
        try await self.checkPage("Edit Mode") { RewriteModeView(service: RewriteModeService(), onClose: {}) }
        try await self.checkPage("Edit Mode, how to use", contains: "Создать новый текст", pressing: "Как пользоваться") {
            RewriteModeView(service: RewriteModeService(), onClose: {})
        }
    }

    /// Windows that open over a page. The page itself never shows their words.
    func testWindowsOverAPageHaveNoEnglishText() async throws {
        let providers = AIEnhancementSettingsViewModel(settings: .shared, menuBarManager: self.menuBar, promptTest: .shared)
        providers.onAppear()
        let ownService = "Свой провайдер, Ваш сервис или сервер"
        for (name, expected, button) in [("new provider", "Локальное подключение", nil), ("form of a provider", "URL сервера", ownService)] {
            try await self.checkPage("Window, \(name)", contains: expected, width: 640, pressing: button) {
                AddProviderSheet(viewModel: providers) { _, _ in EmptyView() }
            }
        }
        try await self.checkPage("Window, what we collect", contains: "Что мы собираем", width: 640) { AnalyticsPrivacyView() }
    }

    func testFilesPageHasNoEnglishText() async throws {
        let store = FileTranscriptionHistoryStore.shared
        let history = PichiKeptSettings(\.saveTranscriptionHistory)
        // Every run of the test program shares this list, so it may hold a file of another test.
        let earlier = (entries: store.makeBackupPayload(), selection: store.selectedEntryID)
        store.clearAll()
        let files = ["Интервью", "Лекция по истории", "Совещание в понедельник", "Заметки в дороге", "Разговор с подрядчиком",
                     "Подкаст, черновик", "Урок музыки", "Экскурсия", "Репетиция", "Вопросы слушателей"].map { name in
            TranscriptionResult(text: "Расскажите о первом проекте.", confidence: 0.9, duration: 65, processingTime: 1,
                                fileName: "\(name).m4a")
        }
        let asr = AppServices.shared.asr
        func page() -> some View {
            FileTranscriptionView(asrService: asr, transcriptionService: FileTranscriptionService(asrService: asr))
        }
        defer {
            store.clearAll()
            store.restore(from: earlier.entries)
            store.selectedEntryID = earlier.selection
            history.restore()
        }
        try await self.checkPage("Files, none yet") { page() }
        files.forEach { store.addEntry($0) }
        store.selectedEntryID = nil
        try await self.checkPage("Files", contains: "Интервью") { page() }
        SettingsStore.shared.saveTranscriptionHistory = false
        try await self.checkPage("Files, history off", contains: "История выключена: новые результаты не сохраняются") { page() }
    }

    func testYearInReviewHasNoEnglishText() async throws {
        let review = PichiYearReviewFixture.review()
        let defaults = PrivateProfileDefaults.shared
        let key = "yearReview.collapsed"
        let collapsed = defaults.object(forKey: key)
        defer { if let collapsed { defaults.set(collapsed, forKey: key) } else { defaults.removeObject(forKey: key) } }
        for (name, year) in [("cover", 0), ("banner", review.period.year)] {
            defaults.set(year, forKey: key)
            try await self.checkPage("Year in Review, \(name)", contains: "Посмотреть мой год") {
                YearReviewView(review: review, playingYear: .constant(nil)).padding(24)
            }
        }
        try await self.checkPage("Year in Review, Home", contains: "Ваш год вслух") {
            ReviewHomeBanner(year: review.period.year, play: {}, dismiss: {}).padding(24)
        }
        let story = PichiInterfaceLanguageOverride.run(.russian) { Array(PichiYearReviewFixture.story().dropFirst()) }
        for (index, scene) in story.enumerated() where [.privacy, .apps, .finale].contains(scene.id) {
            try await self.checkPage("Year in Review, \(scene.id.rawValue)", contains: "Назад") {
                ReviewStage(slide: PichiYearReviewFixture.slide(scene), position: index, total: story.count, close: {}, navigate: { _ in })
            }
        }
        try await self.checkPage("Year in Review, sharing", contains: "Поделиться") {
            YearReviewShareSheet(slide: PichiYearReviewFixture.slide(story[0]))
        }
    }

    func testMeetingPagesHaveNoEnglishText() async throws {
        let settings = SettingsStore.shared
        let calendar = (isOn: settings.meetingCalendarEnabled, isDismissed: settings.meetingCalendarPromptDismissed)
        let notes = AppServices.shared.meetingNotes
        let directory = PichiMeetingUIFixtures.temporaryDirectory("PichiRussianPagesTests")
        // The list would read this Mac's calendar for its prompt.
        settings.meetingCalendarEnabled = false
        settings.meetingCalendarPromptDismissed = true
        defer {
            settings.meetingCalendarEnabled = calendar.isOn
            settings.meetingCalendarPromptDismissed = calendar.isDismissed
            AppServices.shared.meetingNotes = notes
            try? FileManager.default.removeItem(at: directory)
        }
        let store = MeetingSessionStore(rootDirectory: directory)
        let sessions = Self.meetings()
        try await store.create(sessions.finished)
        try await store.create(sessions.interrupted)
        for session in sessions.earlier { try await store.create(session) }
        let coordinator = try PichiMeetingUICoordinators.make(store: store)
        let pages: [(name: String, route: MeetingRoute?, text: String)] = [
            ("Meetings", nil, "Планёрка"),
            ("Meetings, new recording", .newRecording, "Участвуйте в разговоре."),
            ("Meetings, finished", .meeting(sessions.finished.id), "Начнём с плана"),
            ("Meetings, interrupted", .meeting(sessions.interrupted.id), "Обсудить сроки"),
        ]
        for page in pages {
            let history = MeetingHistorySnapshot { try await store.loadHistory() }
            try await self.checkPage(page.name, contains: page.text) {
                MeetingTranscriptionView(
                    coordinator: coordinator, asrService: AppServices.shared.asr, historySnapshot: history,
                    requestedRoute: .constant(page.route), onOpenVoiceEngine: {}, onOpenSettings: { _ in }
                )
            }
        }
    }

    /// S1 Mini is another maker's model, so its page does not announce the parent's coming ones.
    func testCleanupPageAnnouncesNoModelsOfAnotherMaker() async throws {
        let texts = try await self.texts(of: "Models, text models") {
            ModelsScreen(
                appServices: AppServices.shared, menuBarManager: self.menuBar, section: .constant(.cleanupPicker),
                cleanupStyleToReveal: .constant(nil), activeShortcutRecordingTarget: .constant(nil),
                shortcutRecordingMessage: .constant(nil), openFeedback: { _ in }
            )
        }
        XCTAssertTrue(texts.contains { $0.contains("S1") }, "The page lists the model this app cleans text with")
        for title in PrivateAIUpcomingModel.allCases.map(\.title) {
            XCTAssertFalse(texts.contains { $0.contains(title) }, "The page announces \(title)")
        }
    }

    /// The parent builds this sentence from English words.
    func testTheNoteAboutCleanupModelsLeftOutIsARussianSentence() {
        func model(_ name: String, _ languages: [String]) -> PrivateAIRegisteredModel {
            PrivateAIRegisteredModel(
                displayName: name, detail: "", isEnabled: true, parameterCount: "", recommendedMemoryGB: 8,
                artifact: PrivateAIModelArtifact(identifier: name, filename: name, downloadURL: nil, sha256: nil, byteCount: nil, version: nil),
                supportedLanguageIDs: languages
            )
        }
        func note(_ models: [PrivateAIRegisteredModel]) -> String? {
            CleanupModelPickerContent(languageID: "ru", languageName: "Русский", models: models, recommendedModelID: nil).listNote
        }
        PichiInterfaceLanguageOverride.run(.russian) {
            let fitting = model("Big", ["en", "ru"])
            XCTAssertEqual(note([fitting, model("Mini", ["en"])]), "Mini не поддерживает русский.")
            XCTAssertEqual(note([fitting, model("Mini", ["en"]), model("Pico", ["de"])]), "Mini и Pico не поддерживают русский.")
            XCTAssertNil(note([fitting]))
        }
    }

    /// Places of a fixed width that the parent sized for the English words. A longer word is cut there, and nothing
    /// but the picture shows it.
    func testRussianWordsFitTheirFixedPlaces() throws {
        let theme = try Self.theme(.light)
        let places: [(key: String, width: CGFloat)] = [
            ("Record shortcut", ShortcutKeyField.width - 14), ("Press keys…", ShortcutKeyField.width - 14),
            // The cleanup column of the shortcuts, without the margins and the arrow of its dropdown.
            ("Basic \u{2014} No cleanup", 184 - 42),
            // What the two model pickers leave for the request in Edit Mode.
            ("Ask me to write or edit...", 155), ("How should I edit this?", 155),
        ]
        for (key, width) in places {
            let text = AppLocalization.text(key, language: .russian, bundle: .main)
            XCTAssertTrue(Self.isRussian(text), "\(key) has a translation")
            let whole = NSHostingController(rootView: Text(verbatim: text).font(theme.typography.bodySmall))
                .sizeThatFits(in: NSSize(width: 1000, height: 100)).width
            XCTAssertLessThanOrEqual(whole, width, "\(text) is cut")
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
        names.formUnion([SettingsStore.PrivateAIBackendPreference.llama, .mlx].map(\.displayName))
        names.formUnion(SettingsStore.SpokenSendKey.allCases.map(\.displayName))
        names.formUnion(FluidServeSkillInstaller.Agent.allCases.map(\.displayName))
        names.formUnion(CloudTextProvider.registered.map(\.name))
        names.formUnion([PrivateAIProviderFeature.displayName, AppBrand.appName, AppBrand.meetingName])
        return names
    }()

    /// Ten dictations of the last hours, so the pages show their rows and not only what they say when they are empty.
    private func withDictations(_ body: () async throws -> Void) async rethrows {
        let store = TranscriptionHistoryStore.shared
        let selection = store.selectedEntryID
        let dictations = [
            ("Telegram", "Встречаемся в семь у входа"), ("Mail", "Спасибо, договор получил, отвечу до пятницы."),
            ("Notes", "Купить билеты и забронировать гостиницу"), ("Safari", "погода в Казани на выходные"),
            ("Telegram", "Буду через десять минут"), ("Slack", "Созвон переносим на среду, приглашение обновлю."),
            ("Notes", "Идеи для осеннего выпуска"), ("Mail", "Подскажите, пожалуйста, когда ждать образцы?"),
            ("Telegram", "Хорошо, договорились"), ("Slack", "Отчёт отправлю сегодня вечером, цифры уже готовы."),
        ]
        let ids = dictations.enumerated().map { index, dictation in
            let id = UUID()
            let timestamp = Date().addingTimeInterval(Double(index - dictations.count) * 1500)
            store.addEntry(id: id, timestamp: timestamp, rawText: dictation.1, processedText: dictation.1, appName: dictation.0, windowTitle: "")
            return id
        }
        defer {
            store.deleteEntries(ids: Set(ids))
            store.selectedEntryID = selection
        }
        try await body()
    }

    private func withWords(_ body: () async throws -> Void) async rethrows {
        let words = SettingsStore.shared.customDictionaryEntries
        defer { SettingsStore.shared.customDictionaryEntries = words; ASRService.invalidateDictionaryCache() }
        SettingsStore.shared.customDictionaryEntries = [
            ("ёлкина", "Ёлкина"), ("питер", "Санкт-Петербург"), ("кубернетис", "Кубернетес"), ("эн дэ эс", "НДС"), ("тэ зэ", "техническое задание"),
            ("пичи войс", "Пичи Войс"), ("гос услуги", "Госуслуги"), ("сбер", "Сбер"), ("ка пи ай", "КПЭ"), ("подмосковье", "Московская область"),
        ].map { SettingsStore.CustomDictionaryEntry(triggers: [$0.0], replacement: $0.1) }
        try await body()
    }

    private static func meetings() -> (finished: MeetingSession, interrupted: MeetingSession, earlier: [MeetingSession]) {
        var finished = PichiMeetingUIFixtures.withTranscript(
            PichiMeetingUIFixtures.withFinalizedAudio(PichiMeetingUIFixtures.session(
                "Планёрка", state: .completed, startedAt: Date().addingTimeInterval(-7200)
            )),
            texts: ["Начнём с плана на неделю.", "Отчёт будет в среду, осталось сверить цифры за сентябрь.", "Кто сверит?", "Я возьму до вторника.",
                    "Тогда в четверг показываем заказчику.", "Он просил ещё смету на второй этап.", "Смета готова, пришлю после созвона.",
                    "Есть вопросы по срокам?", "Нет, успеваем.", "Договорились."],
            names: ["Анна", "Борис"]
        )
        var interrupted = PichiMeetingUIFixtures.session("Созвон с заказчиком", state: .failed, startedAt: Date().addingTimeInterval(-10_800))
        interrupted.notes = "Обсудить сроки"
        finished.profileOwnership = .guest
        interrupted.profileOwnership = .guest
        let earlier = ["Разбор заявок", "Встреча с поставщиком", "Обзор макетов", "Собеседование", "План запуска", "Итоги недели",
                       "Бюджет на квартал", "Знакомство с командой"].enumerated().map { index, title in
            var session = PichiMeetingUIFixtures.withTranscript(
                PichiMeetingUIFixtures.withFinalizedAudio(PichiMeetingUIFixtures.session(
                    title, state: .completed, startedAt: Date().addingTimeInterval(-86_400 * Double(index + 1))
                )),
                texts: ["Коллеги, начинаем."], names: ["Анна"]
            )
            session.profileOwnership = .guest
            return session
        }
        return (finished, interrupted, earlier)
    }

    func checkPage(_ page: String, contains expected: String? = nil, width: CGFloat? = nil, pressing button: String? = nil,
                   @ViewBuilder _ content: () -> some View, file: StaticString = #filePath, line: UInt = #line) async throws {
        let texts = try await self.texts(of: page, width: width, until: expected, pressing: button, content)
        XCTAssertTrue(texts.contains(where: Self.isRussian), "\(page) shows no text at all", file: file, line: line)
        if let expected {
            XCTAssertTrue(texts.contains { $0.localizedCaseInsensitiveContains(expected) }, "\(page) lacks \(expected) and says \(texts.sorted())", file: file, line: line)
        }
        let english = PichiInterfaceLanguageOverride.run(.russian) { texts.filter(Self.isUntranslated).sorted() }
        XCTAssertEqual(english, [], "\(page) shows English text in the Russian interface", file: file, line: line)
        // The abbreviated style of the system writes a Russian time ago as "-2 ч".
        let negative = texts.filter { $0.range(of: #"(^|[\s,·])[-\u2212]\d+ (с|мин|ч|дн|нед|мес|г)"#, options: .regularExpression) != nil }
        XCTAssertEqual(negative, [], "\(page) shows a time ago with a minus sign", file: file, line: line)
        // One untranslated word looks like a name, so these are listed beside the picture for a person to read.
        let latin = XCTAttachment(string: texts.filter { !Self.isRussian($0) && $0.contains(where: \.isLetter) }.sorted().joined(separator: "\n"))
        latin.name = "\(page), Latin texts"
        latin.lifetime = .keepAlways
        self.add(latin)
    }

    /// What the page says in the Russian interface once it says `expected`, or anything in Russian. A button named
    /// `button` is pressed as soon as it is there.
    private func texts(of page: String, width: CGFloat? = nil, until expected: String? = nil, pressing button: String? = nil,
                       @ViewBuilder _ content: () -> some View) async throws -> Set<String> {
        try await PichiInterfaceLanguageOverride.run(.russian) {
            let size = NSSize(width: width ?? Self.pageWidth, height: 1600)
            let body = AnyView(content())
            let view = NSHostingView(rootView: self.root(body, size: size, theme: try Self.theme(.light)))
            view.frame = NSRect(origin: .zero, size: size)
            let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -10_000, y: -10_000), size: size),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: .aqua)
            window.contentView = view
            window.orderFrontRegardless()
            defer {
                window.contentView = nil
                window.close()
            }
            var texts: Set<String> = []
            var button = button
            let deadline = Date().addingTimeInterval(5)
            repeat {
                view.layoutSubtreeIfNeeded()
                view.displayIfNeeded()
                try await Task.sleep(for: .milliseconds(50))
                if let name = button, let control = AccessibilityTree.elements(labelled: name, under: view).first {
                    AccessibilityTree.press(control)
                    button = nil
                }
                texts = AccessibilityTree.texts(under: view)
            } while Date() < deadline && !texts.contains { text in
                expected.map { text.localizedCaseInsensitiveContains($0) } ?? Self.isRussian(text)
            }
            // Rows that wait for a background read appear a moment later.
            try await Task.sleep(for: .milliseconds(300))
            view.layoutSubtreeIfNeeded()
            texts.formUnion(AccessibilityTree.texts(under: view))
            try self.keepPicture(of: view, named: "\(page), light")
            window.appearance = NSAppearance(named: .darkAqua)
            view.rootView = self.root(body, size: size, theme: try Self.theme(.dark))
            try await Task.sleep(for: .milliseconds(200))
            view.layoutSubtreeIfNeeded()
            try self.keepPicture(of: view, named: "\(page), dark")
            return texts
        }
    }

    /// The app's own colors, from its brand package. The plain themes of the parent are another look.
    static func theme(_ scheme: ColorScheme) throws -> AppTheme {
        let accent = scheme == .light ? AppBrand.profile.accentLight : AppBrand.profile.accentDark
        return AppTheme.adaptive(accent: try XCTUnwrap(Color(hex: accent)), colorScheme: scheme)
    }

    func root(_ page: AnyView, size: NSSize, theme: AppTheme) -> AnyView {
        AnyView(
            PichiLocalizedContent { page }
                .frame(width: size.width, height: size.height)
                .background(theme.palette.contentBackground)
                .appTheme(theme)
                .tint(theme.palette.accent)
                .environmentObject(AppServices.shared)
                .environmentObject(self.menuBar)
                // An off-screen window may never finish a transition between two screens.
                .transaction { $0.disablesAnimations = true; $0.animation = nil }
        )
    }

    private func keepPicture(of view: NSView, named name: String) throws {
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let picture = XCTAttachment(
            data: try XCTUnwrap(bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.8])),
            uniformTypeIdentifier: "public.jpeg"
        )
        picture.name = name
        picture.lifetime = .keepAlways
        self.add(picture)
    }

    static func isRussian(_ text: String) -> Bool {
        text.unicodeScalars.contains { ("а"..."я").contains($0) || ("А"..."Я").contains($0) || $0 == "ё" || $0 == "Ё" }
    }

    /// An English text that has a Russian translation, or an English phrase that nobody translated.
    static func isUntranslated(_ text: String) -> Bool {
        guard !self.isRussian(text), !self.names.contains(text) else { return false }
        if AppLocalization.text(text, language: .russian, bundle: .main) != AppLocalization.text(text, language: .english, bundle: .main) { return true }
        let words = text.split { !$0.isLetter }.filter { $0.count > 2 && $0.allSatisfy(\.isASCII) }
        let known = Set(self.names.flatMap { $0.split { !$0.isLetter }.map(String.init) })
        return words.filter { !known.contains(String($0)) }.count > 1 && !text.contains("/") && !text.contains("@")
    }

    func settings(_ section: SettingsSection, coordinator: MeetingSessionCoordinator, outputs: [AudioDevice.Device] = []) -> some View {
        let settings = SettingsStore.shared
        return SettingsView(
            selectedSection: section, searchResults: [], searchScrollRequest: 0,
            meetingSettingsEditor: {
                AnyView(MeetingTranscriptionView(
                    coordinator: coordinator, asrService: AppServices.shared.asr, historySnapshot: MeetingHistorySnapshot { [] },
                    onOpenVoiceEngine: {}, onOpenSettings: { _ in }, isSettingsEditor: true
                ))
            },
            microphonePreferenceCoordinator: AppServices.shared.microphonePreferenceCoordinator,
            appear: .constant(true), visualizerNoiseThreshold: .constant(settings.visualizerNoiseThreshold),
            selectedInputUID: .constant(""), selectedOutputUID: .constant(outputs.first?.uid ?? ""),
            inputDevices: .constant([]), outputDevices: .constant(outputs), accessibilityEnabled: .constant(true),
            primaryDictationShortcuts: .constant(settings.primaryDictationShortcuts),
            activeShortcutRecordingTarget: .constant(nil), shortcutRecordingMessage: .constant(nil),
            commandModeShortcut: .constant(nil), rewriteShortcut: .constant(settings.promptModeHotkeyShortcut),
            cancelRecordingShortcut: .constant(nil), pasteLastTranscriptionShortcut: .constant(nil),
            commandModeShortcutEnabled: .constant(true), rewriteShortcutEnabled: .constant(true),
            pasteLastTranscriptionShortcutEnabled: .constant(true), hotkeyMode: .constant(.toggle),
            enableStreamingPreview: .constant(true), copyToClipboard: .constant(false),
            hotkeyManager: nil, menuBarManager: self.menuBar, startRecording: {}, refreshDevices: {},
            openAccessibilitySettings: {}, restartApp: {}, revealAppInFinder: {}, openApplicationsFolder: {}
        )
    }
}
