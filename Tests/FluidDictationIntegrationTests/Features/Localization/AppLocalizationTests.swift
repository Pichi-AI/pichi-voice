@testable import FluidVoice_Debug
import Foundation
import XCTest

final class AppLocalizationTests: XCTestCase {
    @MainActor
    func testShortcutPresentationLocalizesNamedKeysWithoutChangingMatchingOrCoding() throws {
        let shortcut = HotkeyShortcut(keyCode: 61, modifierFlags: [])
        let encoded = try JSONEncoder().encode(shortcut)
        XCTAssertEqual(shortcut.displayString, AppLocalization.language == .russian ? "Правая ⌥" : "Right ⌥")
        XCTAssertEqual(shortcut.keyCode, 61)
        XCTAssertEqual(try JSONDecoder().decode(HotkeyShortcut.self, from: encoded), shortcut)
        XCTAssertTrue(shortcut.modifierFlags.isEmpty)
        XCTAssertEqual(HotkeyShortcut.mouseButtonToString(4),
                       AppLocalization.language == .russian ? "Кнопка мыши 5" : "Mouse 5")
        XCTAssertEqual(HotkeyShortcut.mouseButtonToString(0),
                       AppLocalization.language == .russian ? "Левая кнопка мыши" : "Left Click")
        XCTAssertEqual(HotkeyShortcut.keyCodeToString(49), AppLocalization.language == .russian ? "Пробел" : "Space")
    }

    @MainActor
    func testUserFacingFailureFamiliesUseCompiledCatalogAndKeepArgumentsVerbatim() {
        let data = "fixture/Settings %@"
        let path = URL(fileURLWithPath: "/tmp/\(data)")
        let cases: [(Error, String, String)] = [
            (AIProcessingError.missingAPIKey(provider: data), "API key not set for \(data)", "Не задан ключ API для \(data)"),
            (CompactSpeechModelArchiveTransport.Failure.unsafePartial(path),
             "Voice model download files are unsafe at \(path.path). Remove that file or folder and try again.",
             "Файлы загрузки модели по адресу \(path.path) небезопасны. Удалите этот файл или папку и попробуйте снова."),
            (ParakeetArchiveInstaller.InstallError.fileMismatch(data), "The downloaded model failed verification (\(data)).", "Загруженная модель не прошла проверку (\(data))."),
            (ParakeetArchiveDownloader.DownloadError.cleanupFailed(path), "Voice model temporary files could not be removed: \(path.path)", "Не удалось удалить временные файлы модели речи: \(path.path)"),
            (BackupServiceError.operationInProgress, "A backup import or export is already running. Wait for it to finish, then try again.", "Импорт или экспорт резервной копии уже выполняется. Дождитесь завершения и попробуйте снова."),
            (DictationAudioHistoryError.zipFailed(data), "Could not create export zip. \(data)", "Не удалось создать архив экспорта. \(data)"),
            (KeychainServiceError.invalidData, "Failed to convert key data.", "Не удалось преобразовать данные ключа."),
            (ExternalCoreMLArtifactsValidationError.unexpectedSampleRate(expected: 16_000, actual: 8_000), "Unexpected sample rate 8000. Expected 16000.", "Неожиданная частота дискретизации 8000. Ожидалась 16000."),
            (LLMError.timeout(30), "Request timed out after 30 seconds", "Время ожидания запроса истекло через 30 с"),
            (FeedbackClient.Failure.notConfigured, "Use the support link for this distribution.", "Воспользуйтесь ссылкой поддержки для этой сборки."),
            (ASRActivityError.settingsRestoreUnavailable, "Finish the current recording, transcription, microphone preview, or voice model operation, then import the backup again.", "Завершите запись, распознавание, проверку микрофона или операцию с моделью речи, затем повторите импорт резервной копии."),
            (MeetingProviderOptionsError.unsupportedASRModel(data), "The meeting backend cannot use the requested speech model (\(data)).", "Механизм распознавания встреч не может использовать выбранную модель речи (\(data))."),
            (ModelRepository.FetchError.networkError(details: data), "Network error: \(data)", "Ошибка сети: \(data)"),
            (MeetingProcessingError.providerDoesNotSupportLanguage(data), "The selected speech model cannot transcribe meeting language \(data).", "Выбранная модель речи не поддерживает язык встречи \(data)."),
            (MeetingPostProcessingError.notReady, "The meeting summary model is not installed or ready.", "Модель итогов встречи не установлена или не готова."),
            (MeetingModelResidencyError.busy, "Models are busy. Wait for the current model operation to finish.", "Модели заняты. Дождитесь завершения текущей операции с моделью."),
            (MeetingASRPreparationError.preparationInProgress, "Meeting transcription preparation is already in progress.", "Подготовка к распознаванию встречи уже выполняется."),
            (MeetingDomainError.emptySpeakerName, "Speaker name cannot be empty.", "Имя участника не может быть пустым."),
            (MeetingModelValidationError.unsupportedSchema(999), "Unsupported meeting schema version 999.", "Неподдерживаемая версия формата встречи: 999."),
            (MeetingCoordinatorError.noActiveMeeting, "There is no active meeting.", "Нет текущей встречи."),
            (MeetingSessionStoreError.unsupportedSchema(999), "This meeting was created with unsupported schema version 999.", "Эта встреча создана в неподдерживаемой версии формата: 999."),
        ]
        for (error, english, russian) in cases {
            XCTAssertEqual(error.localizedDescription, AppLocalization.language == .russian ? russian : english)
        }
        XCTAssertEqual(LLMError.networkError(URLError(.notConnectedToInternet)).localizedDescription,
                       AppLocalization.language == .russian ? "Ошибка сети: нет подключения к интернету." : "Network error: no internet connection.")
        XCTAssertEqual(PronunciationDictionaryStoreError.outdatedModelRevision.localizedDescription,
                       AppLocalization.language == .russian
                       ? "Эти записи произношения используют устаревшую модель речи. Заново обучите это слово голосом. Ваши слова и текстовые исправления сохранены."
                       : "These pronunciation recordings use an older voice model. Retrain this word by voice. Your custom words and text corrections remain saved.")
        XCTAssertEqual(MeetingDiarizationModelStore.userMessage(for: URLError(.notConnectedToInternet)),
                       AppLocalization.language == .russian
                       ? "Не удалось загрузить модель определения участников. Проверьте соединение с интернетом и попробуйте снова."
                       : "Couldn't download the speaker model. Check your internet connection and try again.")
    }

    func testUpdateFailuresRenderSelectedLanguageAndRetainRecoveryPaths() {
        let russian = AppLocalization.language == .russian
        XCTAssertEqual(SimpleUpdateError.downloadFailed.errorDescription,
                       russian ? "Не удалось загрузить обновление." : "Failed to download update.")
        XCTAssertEqual(UpdateBundleValidator.ValidationError.identityMismatch.errorDescription,
                       russian ? "Обновление предназначено для другого приложения." : "The update belongs to a different application.")
        let root = URL(fileURLWithPath: "/tmp/fixture/No Updates %@")
        let error = SimpleUpdateError.downloadFailed
        let backup = UpdateRollbackBackup.Failure(retainedDirectoryURL: root, underlyingError: error)
        XCTAssertEqual(backup.errorDescription, russian
            ? "Не удалось создать резервную копию приложения. Установленная версия сохранена. Резервные файлы сохранены в папке: \(root.path). Не удалось загрузить обновление."
            : "The current app could not be backed up. Nothing was replaced. Retained backup files: \(root.path). Failed to download update.")
        let replacement = UpdateAppReplacement.Failure(operation: .recovery, recoveryDirectoryURL: root, underlyingError: error)
        XCTAssertTrue(replacement.errorDescription!.contains(root.path))
        XCTAssertTrue(replacement.errorDescription!.contains(russian ? "Восстановление предыдущей версии" : "Restoring previous app"))
        XCTAssertEqual(SimpleUpdateError.stagingCleanupFailed(root.path).errorDescription, russian
            ? "Не удалось удалить временные файлы предыдущего обновления. Они сохранены в папке: \(root.path)."
            : "The previous update could not be cleaned up. Retained staging: \(root.path).")
    }

    func testCompiledUpdateCopyUsesRussianWhilePreservingVersionAndDiagnosticArguments() {
        let copy = [
            "No Updates": "Обновлений нет", "No Beta Updates": "Новых бета-версий нет",
            "Update Available": "Доступно обновление", "Update Check Failed": "Не удалось проверить обновления",
            "Update Failed": "Не удалось установить обновление", "Install Now": "Установить",
            "Later": "Позже", "OK": "Понятно", "History could not be saved": "Не удалось сохранить историю",
            "Keep Open": "Не закрывать", "Quit Anyway": "Всё равно завершить",
            "Failed to download update.": "Не удалось загрузить обновление.",
            "No rollback backup is available.": "Резервной копии для отката нет.",
        ]
        for (key, russian) in copy {
            XCTAssertEqual(AppLocalization.text(key, language: .russian, bundle: .main), russian)
            XCTAssertEqual(AppLocalization.text(key, language: .english, bundle: .main), key)
        }
        let version = "0.2.3-beta.1"
        XCTAssertEqual(AppBrand.format("Installing FluidVoice %@", profile: AppBrand.profile, language: .russian,
                                       arguments: [version]), "Установка \(AppBrand.appName) \(version)")
        XCTAssertEqual(AppBrand.format("FluidVoice %@ is now available. The app will restart automatically after installation.",
                                       profile: AppBrand.profile, language: .russian, arguments: [version]),
                       "Доступна версия \(AppBrand.appName) \(version). После установки приложение автоматически перезапустится.")
        let path = "/Users/fixture/No Updates %@/Pichi Voice.app"
        XCTAssertEqual(AppLocalization.format("The app could not restart. Your previous version is saved at %@.",
                                                language: .russian, bundle: .main, arguments: [path]),
                       "Не удалось перезапустить приложение. Предыдущая версия сохранена по адресу: \(path).")
    }

    func testHistoryDeletionWarnsAboutAudioAndPinnedDictationsInBothLanguages() {
        let copy = [
            "Clear History and Reset Stats…": "Очистить историю и сбросить статистику…",
            "Delete all dictations?": "Удалить все диктовки?",
            "Delete this dictation?": "Удалить эту диктовку?",
            "The recording and transcript will be permanently deleted from this Mac.": "Запись и расшифровка будут безвозвратно удалены с этого Mac.",
            "Pause playback": "Приостановить воспроизведение",
        ]
        for (key, russian) in copy {
            XCTAssertEqual(AppLocalization.text(key, language: .russian, bundle: .main), russian)
            XCTAssertEqual(AppLocalization.text(key, language: .english, bundle: .main), key)
        }
        let key = "All dictations (%lld), including pinned ones, will be permanently deleted from this Mac along with their transcripts and saved audio. Your statistics will reset."
        let english = AppLocalization.format(key, language: .english, bundle: .main, arguments: [Int64(21)])
        let russian = AppLocalization.format(key, language: .russian, bundle: .main, arguments: [Int64(21)])
        for part in ["(21)", "pinned", "transcripts", "saved audio", "statistics"] { XCTAssertTrue(english.contains(part)) }
        for part in ["(21)", "закреплённые", "расшифровки", "аудиозаписи", "Статистика"] { XCTAssertTrue(russian.contains(part)) }
    }

    func testHoldSpaceMuteCopyUsesCompiledEnglishAndRussianResources() {
        let copy = [
            "Hold Space to Mute": "Отключать микрофон при удержании пробела",
            "During dictation, hold Space to mute and release to resume. A quick tap types a space. Other Space shortcuts take priority.": "Во время диктовки удерживайте пробел, чтобы отключить микрофон, и отпустите для продолжения. Короткое нажатие вводит пробел. Другие сочетания клавиш с пробелом имеют приоритет.",
            "Muted": "Микрофон выключен",
            "Dictation muted. Release Space to resume.": "Микрофон диктовки выключен. Отпустите пробел для продолжения.",
            "Release Space to resume dictation": "Отпустите пробел, чтобы продолжить диктовку",
        ]
        for (key, russian) in copy {
            XCTAssertEqual(AppLocalization.text(key, language: .russian, bundle: .main), russian)
            XCTAssertEqual(AppLocalization.text(key, language: .english, bundle: .main), key)
        }
    }

    /// Alerts, notifications and shortcut conflicts used to reach the Russian interface in English.
    func testDictationAlertsNotificationsAndShortcutConflictsHaveRussianText() {
        let sources = [
            "Dictation Unavailable", "Microphone Unavailable", "Recording Error", "Recording Stopped", "Download Failed",
            "The microphone could not recover after the audio device changed. %@", "Failed to start audio recording: %@",
            "No usable microphone is available. Open your MacBook or connect a microphone, then try again.",
            "Speech recognition needs recovery", "Command Awaiting Approval", "Setup Isn't Complete", "Finish %@ to continue.",
            "Model Activation Failed", "Language Change Failed", "Model Download Failed", "Model Deletion Failed", "Summary in Progress",
            "Typed raw transcription instead.", "Command Mode needs setup",
            "Some tracks are missing, but captured audio was preserved.", "No finalized audio survived.",
            "Bluetooth microphone mode can reduce headphone playback quality. Prefer a wired, USB, or display microphone when available.",
            "Duplicate with %@", "Overlaps %@ — use a different modifier key", "Primary Dictation Shortcut",
            "Secondary Dictation Shortcut", "Edit Mode", "Cancel Recording", "Paste Last Transcription", "Prompt Shortcut",
        ]
        for source in sources {
            let russian = AppLocalization.text(source, language: .russian, bundle: .main)
            XCTAssertNotNil(russian.range(of: "[А-Яа-яЁё]", options: .regularExpression), source)
            XCTAssertEqual(AppLocalization.text(source, language: .english, bundle: .main), source)
        }
        let analytics = AppLocalization.text("You can disable detailed analytics anytime in Settings → Share Detailed Anonymous Analytics.",
                                             language: .russian, bundle: .main)
        let control = AppLocalization.text("Share Detailed Anonymous Analytics", language: .russian, bundle: .main)
        XCTAssertTrue(analytics.contains(control), "The page must name the switch as Settings does")
    }

    @MainActor
    func testFormerlyEnglishMacTextsHaveRussianText() {
        let sources = [
            "Speech recognition",
            "Use model",
            "Download & use",
            "Use %@ for speech recognition",
            "Download and use %@ for speech recognition",
            "Use %@ for AI cleanup",
            "Download and use %@ for AI cleanup",
            "Activating…",
            "Downloading…",
            "The model could not be activated. Please try again.",
            "Our most accurate speech model, running privately on your Mac.",
            "Accurate on-device dictation with a lighter memory footprint.",
            "The best match for %@ on your Mac.",
            "A strong match for your language.",
            "%@ Your words appear when you stop talking.",
            "Polish your words privately on your Mac.",
            "Smallest & fastest",
            "Everyday dictation with basic cleanup and formatting.",
            "Better structure, formatting and corrections.",
            "Multilingual",
            "The original Fluid model",
            "Will be deprecated soon. Cleanup and formatting across languages.",
            "On-device cleanup",
            "On-device",
            "English only",
            "English, German, Spanish, French, Portuguese",
            "Multilingual. Faster, smarter, smaller Fluid 1",
            "API key missing",
            "Choose a model",
            "These spellings are already covered. No new spelling corrections were saved.",
            "Reached maximum steps limit. Please review the progress and continue if needed.",
            "⚠️ Confirmation needed in Command Mode window",
            "Reprocessing...",
            "Inserting",
            "Text inserted — send skipped",
            "Couldn't send",
            "Couldn't insert or send",
            "%@ did not report ready.",
            "Could not save API key to Keychain. Grant access and try again.",
            "Base URL is required for %@",
            "API key is required for %@. Enter your API key above.",
            "Select a model before verifying. You may need to add a model manually for %@.",
            "Invalid Base URL format: '%@' could not be parsed as a URL",
            "Internal error: Failed to create test request payload",
            "Unexpected response type from server",
            "Connection to %@ timed out. Check if the base URL is correct and the service is available.",
            "Cannot connect. Is the %@ server running? Check that the local server is started.",
            "Cannot connect to %@. Check your internet connection and base URL.",
            "Network connection lost while connecting to %@. Check your internet connection.",
            "No internet connection. Connect to the internet to verify %@.",
            "SSL/TLS error connecting to %@. The server's certificate may be invalid.",
            "Cannot find host. Check if the base URL for %@ is spelled correctly.",
            "No models returned from API",
            "Download URL is not configured yet.",
            "Model downloaded, but verification failed.",
            "Model did not report ready.",
            "The new model failed verification. The previous model is still active. %@",
            "Update failed. The previous model is still active. %@",
            "Generated by AI on your Mac. May contain mistakes.",
            "Generated by AI. May contain mistakes.",
            "Meeting transcription backend \"%@\" is not available.",
            "Meeting backend \"%@\" resolved to a backend identifying itself as \"%@\".",
            "Meeting backend \"%@\" asked to process a different recording than the one this attempt was given.",
            "Meeting backend \"%@\" asked for a runtime against a different recording than the one this attempt was given.",
            "Meeting backend \"%@\" has no runtime available in this context.",
            "Meeting backend \"%@\" returned a plan that disagrees with this attempt (%@).",
            "Meeting backend \"%@\" cannot transcribe language %@.",
            "Meeting backend \"%@\" cannot process this session's audio tracks.",
            "Meeting backend \"%@\" returned an outcome that does not match its declared %@ result contract.",
            "Couldn't read an image at %@.",
            "Preparing…",
            "Cancelling…",
            "Checking model…",
            "Compact on-device cleanup",
            "Clean up dictation locally on your Mac.",
            "Network error: %@",
            "Error: %@",
            "Thinking...",
            "Model verification failed.",
            "Model files are missing. Download again to repair.",
            "AI cleanup",
            "Try again",
            "Verification failed",
            "Not available yet",
            "Speaker labels need an Apple silicon Mac.",
            "Write a custom prompt before generating.",
            "Meeting recording could not start. %@",
            "voice model",
            "Speech recognition took too long to finish. This recording could not be transcribed.",
        ]
        for source in sources {
            XCTAssertNotEqual(AppLocalization.text(source, language: .russian, bundle: .main), source, source)
            XCTAssertEqual(AppLocalization.text(source, language: .english, bundle: .main), source)
        }

        let russian = AppLocalization.language == .russian
        XCTAssertEqual(DashboardRecommendationsView.actionLabel(name: "Model %@", speech: true, installed: true),
                       russian ? "Использовать Model %@ для распознавания речи" : "Use Model %@ for speech recognition")
        XCTAssertEqual(DashboardRecommendationsController.speechDetail(for: .fluidParakeetPro, languageID: nil),
                       russian ? "Наша самая точная модель распознавания речи, работает только на вашем Mac."
                       : "Our most accurate speech model, running privately on your Mac.")

        let limit = CommandModeService.Message(role: .assistant, content: CommandModeService.Message.stepLimitText, stepType: .failure)
        XCTAssertEqual(limit.content, CommandModeService.Message.stepLimitText, "The stored text stays English")
        XCTAssertEqual(limit.displayContent, AppLocalization.text(CommandModeService.Message.stepLimitText))
        XCTAssertEqual(CommandModeService.Message(role: .assistant, content: "Error: %@ raw", stepType: .failure).displayContent,
                       russian ? "Ошибка: %@ raw" : "Error: %@ raw")
        XCTAssertEqual(CommandModeService.Message(role: .assistant, content: "Error: model reply").displayContent, "Error: model reply")

        XCTAssertEqual(MeetingBackendError.runtimeUnavailable(backend: MeetingBackendID(rawValue: "fixture")).errorDescription,
                       russian ? "Для обработчика встречи «fixture» здесь нет доступной среды выполнения."
                       : "Meeting backend \"fixture\" has no runtime available in this context.")
        XCTAssertEqual(CommandImageAttachment.LoadError.unreadable("/tmp/a.png").errorDescription,
                       russian ? "Не удалось прочитать изображение: /tmp/a.png." : "Couldn't read an image at /tmp/a.png.")
    }

    func testMissingAndUnknownPreferencesDefaultToRussianIndependentlyOfSpeechLanguage() throws {
        let suite = "AppLocalizationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["en"], forKey: "AppleLanguages")
        defaults.set("de", forKey: "WhisperLanguage")
        XCTAssertEqual(PichiInterfaceLanguage.stored(in: defaults), .russian)
        defaults.set("unsupported", forKey: PichiInterfaceLanguage.defaultsKey)
        XCTAssertEqual(PichiInterfaceLanguage.stored(in: defaults), .russian)
    }

    func testChoicePersistsWithoutChangingSpeechOrSummaryPreferences() throws {
        let suite = "AppLocalizationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("ru", forKey: "WhisperLanguage")
        defaults.set("ru", forKey: "MeetingSummaryLanguage")
        PichiInterfaceLanguage.english.persist(in: defaults)
        XCTAssertEqual(PichiInterfaceLanguage.stored(in: defaults), .english)
        XCTAssertEqual(defaults.string(forKey: "WhisperLanguage"), "ru")
        XCTAssertEqual(defaults.string(forKey: "MeetingSummaryLanguage"), "ru")
        PichiInterfaceLanguage.russian.persist(in: defaults)
        XCTAssertEqual(PichiInterfaceLanguage.stored(in: defaults), .russian)
    }

    func testExplicitRussianLookupAndEnglishFallbackLeaveUnknownUserDataAlone() throws {
        try self.withLocalizedBundle { bundle in
            XCTAssertEqual(AppLocalization.text("Settings", language: .russian, bundle: bundle), "Настройки")
            XCTAssertEqual(AppLocalization.text("Settings", language: .english, bundle: bundle), "Settings")
            let privateTranscript = "settings [not a UI key] https://example.invalid/model-id"
            XCTAssertEqual(AppLocalization.text(privateTranscript, language: .russian, bundle: bundle), privateTranscript)
        }
    }

    func testAdditionalCatalogLanguagesAndRegionalFallbackNeedNoSourceCases() throws {
        try self.withLocalizedBundle { bundle in
            let french = try XCTUnwrap(PichiInterfaceLanguage(rawValue: "fr"))
            let regionalFrench = try XCTUnwrap(PichiInterfaceLanguage(rawValue: "fr-CA"))
            XCTAssertTrue(PichiInterfaceLanguage.availableLanguages(in: bundle).contains(french))
            XCTAssertFalse(PichiInterfaceLanguage.availableLanguages(in: bundle).contains { $0.rawValue == "base" })
            XCTAssertEqual(AppLocalization.text("Settings", language: regionalFrench, bundle: bundle), "Paramètres")
            let suite = "AppLocalizationTests.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            regionalFrench.persist(in: defaults)
            XCTAssertEqual(PichiInterfaceLanguage.stored(in: defaults, bundle: bundle), french)
            PichiInterfaceLanguage(rawValue: "de")!.persist(in: defaults)
            XCTAssertEqual(PichiInterfaceLanguage.stored(in: defaults, bundle: bundle), .russian)
        }
    }

    func testLocalizationHappensBeforeBrandSubstitutionAndNeverTranslatesCustomNames() throws {
        try self.withLocalizedBundle { bundle in
            let profile = BrandProfile(
                appName: "Settings", meetingName: "FluidVoice", assistantName: "My AI",
                tagline: "Settings", accentLight: "#123456", accentDark: "#654321",
                website: "https://example.invalid", support: "https://example.invalid/support"
            )
            XCTAssertEqual(AppBrand.text("Welcome to FluidVoice", profile: profile, language: .russian, bundle: bundle), "Добро пожаловать в Settings")
            XCTAssertEqual(AppBrand.substitutingProductNames(in: "FluidMeet / FluidVoice", profile: profile), "FluidVoice / Settings")
            XCTAssertEqual(AppBrand.substitutingProductNames(in: "FLUIDVOICE / Fluid Voice / FLUID INTELLIGENCE", profile: profile), "SETTINGS / Settings / MY AI")
        }
    }

    func testFormattedKeysPreserveArgumentsAndLiteralPercent() throws {
        try self.withLocalizedBundle { bundle in
            XCTAssertEqual(
                AppLocalization.format("Progress: %lld%% for %@", language: .russian, bundle: bundle, arguments: [42, "GigaAM"]),
                "Готово: 42% для GigaAM"
            )
            XCTAssertEqual(
                AppLocalization.format("Progress: %lld%% for %@", language: .english, bundle: bundle, arguments: [42, "GigaAM"]),
                "Progress: 42% for GigaAM"
            )
        }
    }

    func testStatsDurationUsesCompiledCatalogForZeroSubminuteMinutesAndHours() {
        let cases: [(Double, String, String)] = [
            (0, "< 1 min", "< 1 мин"),
            (0.5, "< 1 min", "< 1 мин"),
            (1, "1 min", "1 мин"),
            (21, "21 min", "21 мин"),
            (59.99, "59 min", "59 мин"),
            (60, "1h", "1 ч"),
            (120, "2h", "2 ч"),
            (125.9, "2h 5m", "2 ч 5 мин"),
        ]
        for (minutes, english, russian) in cases {
            XCTAssertEqual(AppLocalization.formattedTimeSaved(minutes: minutes, language: .english), english)
            XCTAssertEqual(AppLocalization.formattedTimeSaved(minutes: minutes, language: .russian), russian)
        }
        XCTAssertEqual(AppLocalization.formattedTimeSaved(minutes: 125.9, hoursOnly: true, language: .english), "2h")
        XCTAssertEqual(AppLocalization.formattedTimeSaved(minutes: 125.9, hoursOnly: true, language: .russian), "2 ч")
        XCTAssertEqual(AppLocalization.formattedTimeSaved(minutes: 21, hoursOnly: true, language: .russian), "21 мин")
    }

    func testStatsDurationAcceptsAdditionalCatalogLanguageWithoutParsingUnitLabels() throws {
        try self.withLocalizedBundle { bundle in
            let french = try XCTUnwrap(PichiInterfaceLanguage(rawValue: "fr-CA"))
            XCTAssertEqual(AppLocalization.formattedTimeSaved(minutes: 0, language: french, bundle: bundle), "moins de 1 minute")
            XCTAssertEqual(AppLocalization.formattedTimeSaved(minutes: 21, language: french, bundle: bundle), "21 minutes")
            XCTAssertEqual(AppLocalization.formattedTimeSaved(minutes: 60, language: french, bundle: bundle), "1 heure(s)")
            XCTAssertEqual(AppLocalization.formattedTimeSaved(minutes: 125, language: french, bundle: bundle), "2 heure(s), 5 minute(s)")
            XCTAssertEqual(AppLocalization.formattedTimeSaved(minutes: 125, hoursOnly: true, language: french, bundle: bundle), "2 heure(s)")
        }
    }

    func testSemanticKeysRetainEnglishFallbackAndSeparateTranslationContexts() throws {
        try self.withLocalizedBundle { bundle in
            XCTAssertEqual(AppLocalization.text("action.edit", language: .russian, bundle: bundle, defaultValue: "Edit"), "Изменить")
            XCTAssertEqual(AppLocalization.text("Edit", language: .russian, bundle: bundle), "Редактирование")
            XCTAssertEqual(AppLocalization.text("action.edit", language: .english, bundle: bundle, defaultValue: "Edit"), "Edit")
            let french = try XCTUnwrap(PichiInterfaceLanguage(rawValue: "fr"))
            XCTAssertEqual(AppLocalization.text("action.edit", language: french, bundle: bundle, defaultValue: "Edit"), "Edit")
            XCTAssertEqual(AppLocalization.text("future.context", language: .russian, bundle: bundle, defaultValue: "Future copy"), "Future copy")
        }
    }

    func testOneEnglishWordWithTwoMeaningsHasTwoRussianTexts() {
        func russian(_ key: String) -> String { AppLocalization.text(key, language: .russian, bundle: .main) }
        XCTAssertEqual(russian("release.latest"), "Последняя", "The badge speaks of a version")
        XCTAssertEqual(russian("Latest"), "Последние", "The button in Command Mode leads to the newest messages")
        XCTAssertNotEqual(russian("Show edge light"), russian("Edge light"), "The switch and the slider below it are two settings")
    }

    func testRelativeTimesAreWordsInBothInterfaceLanguages() {
        let reference = Date(timeIntervalSince1970: 1_790_000_000)
        let expected: [(PichiInterfaceLanguage, [(TimeInterval, String)])] = [
            (.russian, [(0, "сейчас"), (-1080, "18 минут назад"), (-7200, "2 часа назад"), (-86400, "вчера")]),
            (.english, [(0, "now"), (-1080, "18 minutes ago"), (-7200, "2 hours ago"), (-86400, "yesterday")]),
        ]
        for (language, times) in expected {
            for (offset, text) in times {
                XCTAssertEqual(AppLocalization.relativeTime(reference.addingTimeInterval(offset), to: reference, locale: language.locale), text)
            }
        }
    }

    func testDirectionComesFromAppleLanguageMetadataForAnyCatalogLanguage() throws {
        for identifier in ["en", "ru", "fr-CA", "ja", "zh-Hant"] {
            XCTAssertFalse(try XCTUnwrap(PichiInterfaceLanguage(rawValue: identifier)).usesRightToLeftLayout)
        }
        for identifier in ["ar", "ar-SA", "he", "fa-IR", "ur"] {
            XCTAssertTrue(try XCTUnwrap(PichiInterfaceLanguage(rawValue: identifier)).usesRightToLeftLayout)
        }
        XCTAssertEqual(PichiInterfaceLanguage.russian.displayName, "Русский")
        XCTAssertEqual(PichiInterfaceLanguage.english.displayName, "English")
    }

    func testCompiledAppleCatalogChoosesRussianAndEnglishPluralForms() {
        let russian = [0: "0 слов", 1: "1 слово", 2: "2 слова", 5: "5 слов", 11: "11 слов",
                       21: "21 слово", 22: "22 слова", 25: "25 слов", 101: "101 слово", 111: "111 слов"]
        for (count, expected) in russian {
            XCTAssertEqual(AppLocalization.format("%lld words", language: .russian, bundle: .main, arguments: [count]), expected)
        }
        XCTAssertEqual(AppLocalization.format("%lld words", language: .english, bundle: .main, arguments: [1]), "1 word")
        XCTAssertEqual(AppLocalization.format("%lld words", language: .english, bundle: .main, arguments: [2]), "2 words")
        XCTAssertEqual(AppLocalization.format("%lld entries", language: .russian, bundle: .main, arguments: [22]), "22 записи")
        XCTAssertEqual(AppLocalization.format("%lld percent", language: .russian, bundle: .main, arguments: [21]), "21 процент")
    }

    func testCompiledStatsStreakUnitUsesNativeQuantityWithoutRepeatingTheNumber() {
        let russian = [0: "дней подряд", 1: "день подряд", 2: "дня подряд", 5: "дней подряд",
                       11: "дней подряд", 21: "день подряд", 22: "дня подряд"]
        for (count, expected) in russian {
            XCTAssertEqual(AppLocalization.formattedStreakUnit(days: count, language: .russian, bundle: .main), expected)
            XCTAssertEqual(AppLocalization.formattedStreakUnit(days: count, language: .english, bundle: .main), count == 1 ? "day streak" : "days in a row")
        }
    }

    func testCompiledSettingsCopyLocalizesDescriptionsAndSelectedOptionsWithoutChangingStoredIDs() {
        let activationLabels: [HotkeyActivationMode: String] = [
            .toggle: "Переключение", .hold: "Удержание", .automatic: "Автоматически (оба режима)",
        ]
        XCTAssertEqual(HotkeyActivationMode.allCases.map(\.rawValue), ["toggle", "hold", "automatic"])
        for mode in HotkeyActivationMode.allCases {
            XCTAssertEqual(AppLocalization.text(mode.displayName, language: .russian, bundle: .main), activationLabels[mode])
            XCTAssertNotEqual(AppLocalization.text(mode.description, language: .russian, bundle: .main), mode.description)
            XCTAssertEqual(AppLocalization.text(mode.displayName, language: .english, bundle: .main), mode.displayName)
        }

        XCTAssertEqual(SettingsStore.TextInsertionMode.allCases.map(\.rawValue), ["reliablePaste", "standard"])
        XCTAssertEqual(AppLocalization.text(SettingsStore.TextInsertionMode.reliablePaste.displayName, language: .russian, bundle: .main), "Через буфер обмена (рекомендуется)")
        XCTAssertEqual(AppLocalization.text(SettingsStore.TextInsertionMode.standard.displayName, language: .russian, bundle: .main), "Прямая вставка")
        for mode in SettingsStore.TextInsertionMode.allCases {
            XCTAssertNotEqual(AppLocalization.text(mode.description, language: .russian, bundle: .main), mode.description)
            XCTAssertEqual(AppLocalization.text(mode.description, language: .english, bundle: .main), mode.description)
        }
        XCTAssertEqual(SettingsStore.AutomaticDictionarySuggestionFrequency.allCases.map(\.rawValue), [1, 2, 3])
        XCTAssertEqual(SettingsStore.AutomaticDictionarySuggestionFrequency.allCases.map {
            AppLocalization.text($0.displayName, language: .russian, bundle: .main)
        }, ["1 исправления", "2 исправлений", "3 исправлений"])

        let descriptions = [
            "Automatically copy transcribed text to clipboard as a backup.",
            "Store actual microphone audio locally with dictation history. Disabled by default.",
            "Skip Saturday and Sunday when calculating usage streaks. Perfect for weekday-only users.",
            "Avoid transcription when a recording up to four seconds contains only clear silence. Disabled by default to preserve quiet speech.",
            "Say a phrase at the end of dictation to send with your chosen Enter command.",
            "Share anonymous daily feature, insertion performance, onboarding, and model metrics. Never includes transcription text or prompts.",
            "Telemetry is disabled in this distribution.",
        ]
        for description in descriptions {
            XCTAssertNotEqual(AppLocalization.text(description, language: .russian, bundle: .main), description)
            XCTAssertEqual(AppLocalization.text(description, language: .english, bundle: .main), description)
        }
        // Turning history off leaves the Command Mode chats in place, so the privacy setting says so.
        let historyDescription = "Save dictation and file transcripts for history and stats. Disable for privacy."
        XCTAssertTrue(AppLocalization.text(historyDescription, language: .english, bundle: .main).contains("Command Mode chats"))
        XCTAssertTrue(AppLocalization.text(historyDescription, language: .russian, bundle: .main).contains("Чаты режима команд"))
        let privacyCopy = AppLocalization.text("For privacy questions, contact our support team.", language: .russian, bundle: .main)
        XCTAssertEqual(privacyCopy, "По вопросам конфиденциальности обратитесь в службу поддержки.")
        XCTAssertNotNil(privacyCopy.range(of: AppLocalization.text("support team", language: .russian, bundle: .main)))
    }

    /// The settings page, its rows and the search name the recording indicator with one word.
    func testOverlayPageAndItsRowsUseOneRussianName() {
        func russian(_ key: String) -> String { AppLocalization.text(key, language: .russian, bundle: .main).lowercased() }
        XCTAssertEqual(russian("Overlay Position"), russian("Overlay position"))
        for row in ["Overlay Position", "Overlay size", "Dictation Overlay Size", "Meeting Overlay", "Animate overlay closing"] {
            XCTAssertTrue(russian(row).contains(russian("Overlay")), "\(row): \(russian(row))")
        }
    }

    func testCompiledSettingsAlertsPreserveBrandPathAndDateArgumentsAndUseNativePlurals() {
        let profile = BrandProfile(
            appName: "Settings 100%", meetingName: "My meetings", assistantName: "My AI",
            tagline: "My product", accentLight: "#123456", accentDark: "#654321",
            website: "https://example.invalid", support: "https://example.invalid/support"
        )
        let path = "/tmp/FluidVoice/Settings ё %@.json"
        XCTAssertEqual(AppBrand.format("Saved your FluidVoice backup to:\n%@", profile: profile, language: .russian,
                                       bundle: .main, arguments: [path]), "Резервная копия Settings 100% сохранена:\n\(path)")
        XCTAssertEqual(AppLocalization.format("Saved your dictation audio export to:\n%@", language: .russian,
                                                bundle: .main, arguments: [path]), "Экспорт аудиозаписей диктовок сохранён:\n\(path)")
        let exportedDate = "Settings ё 10.10.2026, 12:34"
        let importBody = "This replaces your current settings, prompt profiles, and stats history.\n\nExported: %@\nAPI keys are not included and will not be changed."
        for language in [PichiInterfaceLanguage.english, .russian] {
            XCTAssertTrue(AppLocalization.format(importBody, language: language, bundle: .main, arguments: [exportedDate]).contains(exportedDate))
            XCTAssertTrue(AppLocalization.format("This budget is below current audio usage. %@ will delete the oldest saved audio first and keep transcript history.",
                                                    language: language, bundle: .main, arguments: [profile.appName]).contains(profile.appName))
        }
        for (key, expected) in [
            "Import this backup?": "Импортировать эту резервную копию?",
            "Prune saved audio?": "Удалить старые аудиозаписи?",
            "Apply and Prune": "Применить и удалить старые записи",
            "Delete saved audio?": "Удалить сохранённые аудиозаписи?",
            "This removes saved dictation audio only. Transcript history stays intact.": "Будут удалены только сохранённые аудиозаписи диктовок. История расшифровок останется.",
        ] {
            XCTAssertEqual(AppLocalization.text(key, language: .russian, bundle: .main), expected)
            XCTAssertEqual(AppLocalization.text(key, language: .english, bundle: .main), key)
        }
        // Import replaces the dictionary and every dictation too, which the parent's texts leave out.
        for key in ["This replaces your current settings, prompt profiles, and stats history.",
                    "Your settings, prompt profiles, and stats were restored successfully."] {
            for (language, parts) in [(PichiInterfaceLanguage.english, ["prompt profiles", "dictionary", "dictation history", "stats"]),
                                      (.russian, ["профили промптов", "словарь", "история диктовок", "статистика"])] {
                let text = AppLocalization.text(key, language: language, bundle: .main)
                for part in parts { XCTAssertTrue(text.contains(part), "\(part): \(text)") }
            }
        }
        for (key, prefix) in [
            "Deleted oldest saved audio from %lld history entries.": "Удалено старое аудио из",
            "Removed audio from %lld history entries.": "Аудио удалено из",
        ] {
            for (count, noun) in [0: "записей", 1: "записи", 2: "записей", 5: "записей", 11: "записей", 21: "записи", 22: "записей"] {
                XCTAssertEqual(AppLocalization.format(key, language: .russian, bundle: .main, arguments: [Int64(count)]), "\(prefix) \(count) \(noun) истории.")
            }
            XCTAssertTrue(AppLocalization.format(key, language: .english, bundle: .main, arguments: [Int64(1)]).hasSuffix("1 history entry."))
            XCTAssertTrue(AppLocalization.format(key, language: .english, bundle: .main, arguments: [Int64(2)]).hasSuffix("2 history entries."))
        }
    }

    func testMeetingHealthWarningsUseCompiledCatalogWithoutChangingPersistedDiagnostics() throws {
        let warnings = [
            "No meeting audio is being captured while your microphone is active.": "В приложении тихо; микрофон активен.",
            "Capture delivered an invalid audio sample.": "Получен некорректный аудиосэмпл.",
            "Capture delivered audio without a valid presentation timestamp.": "Получено аудио без корректной временной метки.",
            "Capture delivered audio from a retired producer epoch.": "Получено аудио от уже заменённого источника захвата.",
            "Capture audio could not be normalized onto the meeting timeline.": "Не удалось синхронизировать аудио со шкалой времени встречи.",
            "Audio chunk timing was not monotonic.": "Временные метки аудиофрагмента нарушают порядок записи.",
        ]
        let french = try XCTUnwrap(PichiInterfaceLanguage(rawValue: "fr"))
        for (detail, translated) in warnings {
            let english = detail == "No meeting audio is being captured while your microphone is active."
                ? "The app is quiet; your microphone is active." : detail
            var health = MeetingTrackHealth.waiting
            health.status = .degraded
            health.detail = detail
            let stored = try JSONEncoder().encode(health)
            XCTAssertEqual(health.localizedStatusText(language: .russian), translated)
            XCTAssertEqual(health.localizedStatusText(language: .english), english)
            XCTAssertEqual(health.localizedStatusText(language: french), english)
            XCTAssertEqual(try JSONDecoder().decode(MeetingTrackHealth.self, from: stored), health)
            XCTAssertEqual(health.detail, detail)
        }
    }

    func testMeetingHealthPresentationPreservesUnknownDeviceAndWriterDetailsVerbatim() {
        for detail in ["Settings", "Microphone Pichi %ld [ru] https://example.invalid/stream", "Audio writer queue dropped 7 samples while saturated."] {
            var health = MeetingTrackHealth.waiting
            health.status = .unavailable
            health.detail = detail
            XCTAssertEqual(health.localizedStatusText(language: .russian), detail)
            XCTAssertEqual(health.localizedStatusText(language: .english), detail)
        }
        var health = MeetingTrackHealth.waiting
        health.status = .degraded
        XCTAssertEqual(health.localizedStatusText(language: .russian), "Проблема с источником звука")
    }

    @MainActor
    func testPromptIconUsesSelectionIdentityInsteadOfTranslatedOrCustomLabel() {
        XCTAssertEqual(DictationPromptSelectorPresentation.iconName(for: .off, isAppOverrideActive: false), "bolt.fill")
        XCTAssertEqual(DictationPromptSelectorPresentation.iconName(for: .privateAI, isAppOverrideActive: false), "sparkles")
        XCTAssertNil(DictationPromptSelectorPresentation.iconName(for: .privateAI, isAppOverrideActive: true))
        XCTAssertNil(DictationPromptSelectorPresentation.iconName(for: .default, isAppOverrideActive: false))
        // A user's profile named Basic or its Russian translation is not the built-in off selection.
        XCTAssertNil(DictationPromptSelectorPresentation.iconName(for: .profile("Basic"), isAppOverrideActive: false))
        XCTAssertNil(DictationPromptSelectorPresentation.iconName(for: .profile("Базовый"), isAppOverrideActive: false))
    }

    func testPartiallyTranslatedInstalledLanguageFallsBackThroughNativeEnglishPluralResources() throws {
        try self.withLocalizedBundle { bundle in
            let french = try XCTUnwrap(PichiInterfaceLanguage(rawValue: "fr"))
            XCTAssertTrue(PichiInterfaceLanguage.availableLanguages(in: bundle).contains(french))
            XCTAssertEqual(AppLocalization.text("Settings", language: french, bundle: bundle), "Paramètres")
            for (count, expected) in [0: "0 words", 1: "1 word", 2: "2 words"] {
                XCTAssertEqual(AppLocalization.format("%lld words", language: french, bundle: bundle, arguments: [count]), expected)
            }
        }
    }

    func testSummaryCopyUsesOutputCatalogLanguageWhilePreservingAllUserAndModelData() throws {
        try self.withLocalizedBundle { bundle in
            let french = try XCTUnwrap(PichiInterfaceLanguage(rawValue: "fr"))
            let evidence = PichiMeetingSummaryEvidence(segmentID: UUID(), quote: "Settings [Answered] Москва")
            let item = PichiMeetingSummaryItem(text: "User task Settings", evidence: [evidence], owner: "Recap",
                                              deadline: "к пятнице", superseded: true)
            let question = PichiMeetingSummaryItem(text: "User question Settings", evidence: [evidence], resolved: true)
            let document = PichiMeetingSummaryDocument(summary: [.init(text: "User recap Settings", evidence: [evidence])],
                                                       decisions: [], actions: [item], openQuestions: [question])
            let frenchText = document.copyMarkdown(language: french, bundle: bundle)
            XCTAssertTrue(frenchText.hasPrefix("## Récapitulatif\n\nUser recap Settings\n\n> Settings \\[Answered\\] Москва"), frenchText)
            XCTAssertTrue(frenchText.contains("## Actions\n\n\\[Remplacé\\] User task Settings\n"), frenchText)
            XCTAssertTrue(frenchText.contains("Recap\n"), "The owner is user data, not a catalog key: \(frenchText)")
            XCTAssertTrue(frenchText.contains("к пятнице\n"), frenchText)
            XCTAssertTrue(frenchText.contains("## Questions et réponses\n\n\\[Répondu\\] User question Settings"), frenchText)
            XCTAssertTrue(frenchText.contains("## Décisions\n"), frenchText)
            let englishText = document.copyMarkdown(language: .english, bundle: bundle)
            XCTAssertTrue(englishText.hasPrefix("## Recap\n\nUser recap Settings"), englishText)
            XCTAssertTrue(englishText.contains("## Action items\n\n\\[Superseded\\] User task Settings\n"), englishText)
            XCTAssertEqual(item.owner, "Recap")
            XCTAssertEqual(item.evidence[0].quote, "Settings [Answered] Москва")
        }
    }

    private func withLocalizedBundle(_ body: (Bundle) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AppLocalization-\(UUID().uuidString).bundle")
        defer { try? FileManager.default.removeItem(at: directory) }
        let translations = directory.appendingPathComponent("ru.lproj", isDirectory: true)
        try FileManager.default.createDirectory(at: translations, withIntermediateDirectories: true)
        let french = directory.appendingPathComponent("fr.lproj", isDirectory: true)
        try FileManager.default.createDirectory(at: french, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("Base.lproj"), withIntermediateDirectories: true)
        let frenchStrings = try PropertyListSerialization.data(fromPropertyList: [
            "Settings": "Paramètres", "Recap": "Récapitulatif", "Decisions": "Décisions", "Action items": "Actions",
            "Questions and answers": "Questions et réponses", "[Superseded] ": "[Remplacé] ", "[Answered] ": "[Répondu] ",
            "< 1 min": "moins de 1 minute", "%lld min": "%lld minutes", "%lldh": "%lld heure(s)",
            "%lldh %lldm": "%lld heure(s), %lld minute(s)",
        ], format: .xml, options: 0)
        try frenchStrings.write(to: french.appendingPathComponent("Localizable.strings"))
        let english = directory.appendingPathComponent("en.lproj", isDirectory: true)
        try FileManager.default.createDirectory(at: english, withIntermediateDirectories: true)
        let plural: [String: Any] = ["%lld words": [
            "NSStringLocalizedFormatKey": "%#@words@",
            "words": ["NSStringFormatSpecTypeKey": "NSStringPluralRuleType", "NSStringFormatValueTypeKey": "lld",
                      "one": "%lld word", "other": "%lld words"],
        ]]
        let dictionary = try PropertyListSerialization.data(fromPropertyList: plural, format: .xml, options: 0)
        try dictionary.write(to: english.appendingPathComponent("Localizable.stringsdict"))
        let properties = ["CFBundleIdentifier": "ai.pichi.localization.fixture", "CFBundleDevelopmentRegion": "en"]
        let info = try PropertyListSerialization.data(fromPropertyList: properties, format: .xml, options: 0)
        try info.write(to: directory.appendingPathComponent("Info.plist"))
        let strings = [
            "Settings": "Настройки",
            "Edit": "Редактирование",
            "action.edit": "Изменить",
            "Welcome to FluidVoice": "Добро пожаловать в FluidVoice",
            "Progress: %lld%% for %@": "Готово: %lld%% для %@",
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: strings, format: .xml, options: 0)
        try data.write(to: translations.appendingPathComponent("Localizable.strings"))
        try body(XCTUnwrap(Bundle(path: directory.path)))
    }
}
