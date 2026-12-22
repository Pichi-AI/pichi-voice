# Рефакторинг по принципу наименьших изменений

Документ фиксирует архитектурный разбор расхождения Pichi Voice с FluidVoice, изменения первого PR рефакторинга и план следующих шагов. Его цель: чтобы каждое следующее обновление из upstream было дешевле, а собственный код был меньше и понятнее, без потери функций.

## Входные данные

| Что | Ревизия |
| --- | --- |
| Наш `main`, на котором построена ветка | `a452e10a` (PR #89, слияние FluidVoice v1.6.13-beta.2) |
| Upstream `main` | `fc59c463` = тег `v1.6.13-beta.2`, целиком входит в наш `main` |
| Снимок, на котором шёл подробный разбор | `10e8a70d` (30 октября, PR #84) |

Подробные отчёты семи подсистем сделаны на `10e8a70d`. Каждый пункт, который изменён в этом PR, перепроверен на `a452e10a`: уникальность якорного текста, поиск ссылок по всему репозиторию, включая `Tests/`, `scripts/`, `tools/`, `Sources/Mobile/shared-sources.txt` и `Fluid.xcodeproj`.

## Метод

1. Инвентаризация расхождения: `git diff --numstat upstream/main origin/main`, разбивка на новые файлы, изменённые upstream-файлы, пробельные правки и сквозные темы.
2. Карта горячих точек слияния: наш объём правок в upstream-файле, умноженный на объём правок upstream в том же файле с 1.6.11.
3. Семь независимых ревью только на чтение: бэкенд встреч, сессия и конвейер встреч, ASR и текстовые провайдеры, хранение/аккаунт/публикация/приватность, desktop UI/бренд/локализация, мобильное приложение, тесты/инструменты/документация. Каждое утверждение о мёртвом коде требовало поиска по всему репозиторию, включая строковые ссылки и standalone-пробы, которые читают исходники по текстовым маркерам.
4. Проверка изменений: повторный поиск ссылок на новом `main`, синтаксический разбор всех Swift-файлов tree-sitter (991 из 1 044 файлов разбираются без ошибок до изменений, у остальных 53 ограничения грамматики; новых ошибок нет), `bash scripts/dev/check.sh`, независимое автоматическое ревью итоговых коммитов.

Ограничение: в облачном окружении нет Xcode, поэтому сборка macOS/iOS и запуск XCTest/standalone-проб не выполнялись. Всё, что нужно прогнать на Mac, перечислено в разделе «Проверка на Mac».

## Размер расхождения

| Область | Файлов | Добавлено строк | Удалено строк |
| --- | ---: | ---: | ---: |
| `Sources/` | 490 | 141 792 | 11 519 |
| из них новые Swift-файлы | 164 | 44 583 | 0 |
| из них изменённые upstream Swift-файлы | 267 | 29 130 | 11 507 |
| из них `Localizable.xcstrings` | 1 | 66 170 | 0 |
| `Tests/` | 459 | 113 941 | 1 070 |
| `docs/`, `scripts/`, `tools/`, `Prototypes/`, `Vendor/`, `Configuration/`, `.github/`, `.codex/` | 315 | 53 452 | 49 |

Итого 875 новых файлов и 400 изменённых upstream-файлов; ни один upstream-файл не удалён и не переименован. Форку около четырёх недель: 677 коммитов без слияний. 140 из первых 616 начинаются со слов «Keep», «Preserve», «Bound», «Retain», «Restore», «Repair» или «Refresh»; это измеримый след наслоенных исправлений.

## Главный вывод

Мёртвого кода в новых downstream-файлах почти нет: сканирование всех объявлений нашло лишь 13 объявлений, на которые ссылаются только тесты, и все они осознанные тестовые точки входа. Новые возможности в основном подключены через правильные upstream-контракты: `TranscriptionProvider`, `MeetingTranscriptionBackendRegistry`, `PrivateAIProviderFeatureProviding`, `MeetingCaptureControlling`. Стоимость сидит не в объёме функций, а в способе интеграции:

1. **Upstream-код переносится в новые файлы.** Чтобы файл компилировался для iOS, для CLI `fv-serve` или для standalone-пробы, upstream-объявления вырезались в отдельные файлы. После этого каждая правка upstream в этих объявлениях превращается в ручной перенос. Пример из реальной истории: при синхронизации 1.6.13-beta.2 изменение списков языков Parakeet пришлось вручную перенести в `SettingsStoreSpeechModels.swift`. Таких файлов найдено больше десяти.
2. **Сквозные темы протянуты руками через upstream-файлы.** Язык интерфейса (`PichiLocalization`): 115 upstream-файлов, 1 381 добавленная строка. Бренд (`AppBrand`, `BrandPackage`): 83 файла, 315 строк. Приватный профиль: 70 файлов, 638 строк. Только 81 из 267 изменённых upstream Swift-файлов затронут без этих тем.
3. **Параллельная тестовая система.** Около 53 тыс. строк standalone-проб компилируют отдельные исходники через `swiftc`, многие режут Swift-код по текстовым маркерам (422 якоря указывают в файлы, которыми владеет upstream). Эти пробы не запускаются в CI, а их маркеры фиксируют расположение кода: из-за них код выносился в отдельные файлы и не мог вернуться. Один такой непривязанный тест уже падает на `main` (см. «Найдено попутно»).
4. **Наслоение исправлений.** Повторные одинаковые проверки подряд, лестницы перегрузок с пересылающими значениями по умолчанию, растущие наборы флагов совместимости, диагностика в релизной сборке, вручную добавляемые ключи String Catalog (все 3 758 записей имеют состояние `manual`, около 250 не имеют статических ссылок).
5. **Дублирование «трубопровода» между похожими функциями.** Три установщика закреплённых артефактов, пять копий слота «замороженной» конфигурации в провайдерах, четыре хелпера Keychain, пять HTTP-клиентов, два парсера `Retry-After`, три проекции приватного состояния в UI.

Принцип наименьших изменений здесь означает: оставлять upstream-код на его месте и в его виде, а новое поведение подключать через одну точку расширения на функцию.

## Горячие точки слияния

Файлы, которые активно меняет upstream (68 коммитов основной линии с 1.6.11) и которые сильно изменили мы:

| Файл | Правки upstream | Наши правки |
| --- | ---: | ---: |
| `UI/MeetingTranscriptionView.swift` | 522 | 1 790 |
| `Services/Meeting/MeetingSessionCoordinator.swift` | 479 | 1 451 |
| `Persistence/SettingsStore.swift` | 325 | 2 035 (после PR: 1 244) |
| `ContentView.swift` | 530 | 909 |
| `UI/MeetingSessionCanvases.swift` | 445 | 845 |
| `UI/SettingsView.swift` | 598 | 499 |
| `Services/Meeting/MeetingCaptureEngine.swift` | 209 | 1 350 |
| `UI/CustomDictionaryView.swift` | 412 | 630 |
| `Services/DictationContextCapture.swift` | 696 | 342 |
| `Services/FluidAudioProvider.swift` | 341 | 485 |

Отчёты синхронизаций `upstream-sync-1.6.12.md` и `upstream-sync-1.6.13-beta1.md` фиксируют конфликты именно в этих файлах.

## Перенесённый upstream-код

Файлы, которые на самом деле являются вырезанными upstream-объявлениями (перемещение, а не копия):

| Новый файл | Откуда | Причина переноса | Решение |
| --- | --- | --- | --- |
| `SettingsStoreSpeechModels.swift` | `SettingsStore.swift` (`SpeechModel`, языки, `CohereLanguage`) | iOS | **Возвращён в этом PR** |
| `MeetingAudioRetentionPolicy.swift` | `MeetingModels.swift` | причины нет, оба файла в одних таргетах | **Возвращён в этом PR** |
| `SettingsStoreKeys.swift` | `SettingsStore.swift` (`Keys`) | iOS и проба `run_command_model_catalog_tests.sh` | **Возвращён в волне 3a** (`88116e620`): `Keys` снова в `SettingsStore.swift`, собственные ключи в `SettingsStore+PichiKeys.swift` |
| `SettingsStoreMeetingPreferences.swift` | `SettingsStore.swift`, шесть мест | iOS; имя не соответствует содержимому | **Разобран в волне 3a** (`5e3f22582`): блоки upstream на своих местах, собственный код в `SettingsStore+PichiPreferences.swift` и `SettingsStore+MeetingRecordingPreferences.swift` |
| `MeetingPersistenceValidation.swift` | `MeetingModels.swift` | `fv-serve`; причина устарела | **Возвращён в волне 3a** (`54d2fa573`): `validate()` и `validateForPersistence()` снова на местах upstream, собственная `validateAudioSource` рядом с `validate()`, файл удалён, пробы перенацелены |
| `MeetingSavedSummary.swift`, `MeetingPersistedMetadata.swift`, `MeetingCanonicalEvidenceTypes.swift` | контроллер сводок, захват микрофона, evidence | `fv-serve` и iOS | Оставить, вести в чек-листе синхронизации |
| `MeetingCaptureControlling.swift`, `MeetingAudioExporter.swift`, `AudioWaveformBars.swift`, `FlowLayout.swift`, `TranscriptionExecutor.swift` | macOS-only upstream-файлы | iOS | Оставить, вести в чек-листе синхронизации |

Решение для `fv-serve` осознанно расходится с upstream: upstream держит CLI-читатель самодостаточным, а у нас он компилирует 12 файлов приложения ради одной проекции чтения (с 2026-12-09 добавлен `MeetingTranscriptReadingParagraphs.swift`). Это разумно, но создаёт ограничение: ничто, достижимое из `MeetingModels.swift`, включая возвращённые туда проверки сохранности, не должно зависеть от сервисов приложения.

## Выводы по подсистемам

### Бэкенд транскрипции встреч

Скелет upstream (реестр, контракт бэкенда, одна фабрика runtime на запрос, сборщик транскрипта) расширен правильно, модель-специфичных фабрик в общем коде нет. Проблемы:

- **Мёртвый путь идентификации спикеров по окнам PCM** (около 150 строк): атрибуция теперь делается один раз после остановки, но `MeetingPCMIdentityState`, ветка спикеров в `pcmUnits`, `identityLinks` и `pcmAdmission` остались, а upstream-функция `links()` при этом переписана. Удалить и вернуть тело `links()` из upstream. Удалено в волне 3a (`61e653097`); `MeetingPCMIdentityState` остался только для закрепления ресурсов, защиты от параллельных окон и темпа превью и вынесен в `Backend/MeetingPCMIdentityState.swift`.
- **Механизм ограничений PCM-допуска по устройству без единой регистрации** (около 115 строк в upstream-файле `MeetingTranscriptionBackend.swift`, плюс конвейер, строка каталога и тесты). Удалить; вернуть, когда появится измеренное ограничение. Удалено в волне 3a (`cc5bf00c9`); тест отказа входа записи при старте встречи сохранён и переведён на живую ошибку бэкенда (`4c9ef2d58`).
- **Повторная валидация** одного и того же правила на каждом слое; в этом PR убраны доказуемо пустые повторы, остальное требует одной точки входа на фазу.
- **Растущие флаги совместимости:** восемь отпечатков рецептов владельца голоса и восемь булевых флагов политики атрибуции. Заменить таблицей «отпечаток → рецепт», сохранив сами отпечатки.
- **Около 2 000 строк downstream-типов внутри upstream-файлов** (`MeetingProductionParakeetNemotronRuntime.swift`, 813 строк в конце `MeetingLiveModels.swift`). Переносить вместе с правкой проб, которые режут эти файлы по комментариям. В волне 3a (`57dd21efa`) вынесены `MeetingPendingSpeech`, `MeetingRecordingClock`, `MeetingPCMIdentityState` и `MeetingPCMRuntimeDiagnostics` (около 1 500 строк); к началу волны в этих двух файлах было около 2 850 добавленных строк против upstream `9912eca0d` (оценка «около 2 000» сделана на ревизии разбора), теперь остаётся около 1 300, почти все в `MeetingProductionParakeetNemotronRuntime.swift`.
- Вендорный `Nemotron3/` (1 894 строки, Apache-2.0) нужен, пока закреплённый FluidAudio не содержит этот runtime. Неиспользуемый API в нём оставлен намеренно: вендорный код должен совпадать с источником до замены зависимостью.

### Сессия, захват, конвейер и сводки встреч

- **Grounded-сводки не дублируют upstream-шаблоны:** это другой продукт (map-reduce с JSON-схемой и ссылками на реплики). Дублируется обвязка: запись sidecar-файлов (три копии), обновление при смене профиля, запрос к Ollama `/api/chat` (повтор `OllamaChatAdapter`).
- **Допуск записи встроен в `performStartRecording`:** тело выросло примерно с 250 до 500 строк, 15 статических вызовов `PichiMeetingProviderFactory`, проверка «выбор не изменился» повторена 7 раз. Нужен один контракт `admitRecording` у внедряемого `MeetingProcessingControlling`.
- **Лестницы перегрузок** с пересылающими значениями по умолчанию (`prepareMemoryAudio` с четырьмя требованиями при одном вызывающем, `delete` трижды в `MeetingSessionStoring`); у тестовых реализаций предикат PCM-маршрута уже разошёлся с продакшен-реализацией.
- **Переиндентация upstream-кода:** в `MeetingCaptureEngine.start()` 221 строка диффа только пробельная из-за обёртки `do/catch`. Вынести тело в приватную функцию с исходными отступами. Сделано в волне 3a (`86ffea094`): тело перенесено в приватную `performStart` с исходными отступами.
- Три уровня трассировки поверх upstream `AudioTopologyDiagnostics`, восемь upstream-блоков `#if DEBUG` превращены в `#if DEBUG && os(macOS)`. Достаточно iOS-заглушки `AudioTopologyDiagnostics`.

### ASR и текстовые провайдеры

- **`Vendor/TranscribeCpp`** (2 957 строк) копирует upstream-пакет `transcribe-cpp-swift` 0.1.2 ради около 120 строк API `runWhisper`. Единственный потребитель: порог качества Whisper Tiny для коротких записей и логирование. Путь наименьших изменений: предложить эту привязку в upstream-пакет (те же сопровождающие), вернуться к удалённой зависимости и удалить вендорную копию.
- **Копии одного и того же:** слот «замороженной» конфигурации захвата в пяти провайдерах; конвейер «скачать, проверить, атомарно подменить» в трёх хранилищах артефактов (GigaAM, S1-mini, модель приватности). Публикация сведена к одному помощнику `PichiStagedModelDirectory` (`93d5243d5`): одно переименование `renameatx_np` с `RENAME_SWAP` или `RENAME_EXCL`, как в upstream `ParakeetArchiveDownloader`, и уборка этапов завершившихся процессов этого хранилища (папки этапов вида `<префикс><UUID>` без PID от сборок до `93d5243d5` удаляются без проверки владельца). Резервные папки `.backup-<UUID>` и `.replaced-<UUID>` от сборок до атомарной публикации не удаляются: это может быть единственная копия модели. GigaAM возвращает на место единственную проверенную копию, если папки модели нет (`da2272b58`); полный хеш кандидатов считается в отдельной задаче вне главного актора, как при загрузке и импорте (`7f0999873`). Если подходящая копия не одна (две полные или одна полноразмерная повреждённая), ничего не переносится и не удаляется. Решено 2026-12-12 (вопрос владельцу 38): такая неудача запоминается между запусками в `UserDefaults` под ключом `pichiGigaAMFailedBackupRestores` (по пути папки модели), поэтому полный хеш (около 442 МБ на кандидата) не повторяется при каждой подготовке GigaAM (`b8cd27812`, `7be59e187`, `76eae1397`, `64a9d9b38`). Запись хранит ревизию правил восстановления (`restore-rules-2`), отпечаток модели и состояние кандидатов из `PichiStagedModelDirectory.legacyBackupState`: имя каждой папки `.backup-<UUID>` и для каждого файла модели inode, размер, время изменения содержимого и время изменения метаданных (mtime и ctime) или отметку, что файла нет. Добавленный, удалённый, заменённый или перезаписанный кандидат, другой отпечаток модели или другая ревизия правил снова запускают проверку; исчезнувшие кандидаты или неполная папка на месте модели стирают запись. Установленная полная модель запись не трогает: если модель удалить, а кандидаты не изменились, запись снова действует. Не запоминаются отменённый хеш, копия, которую не удалось прочитать, единственная полная копия, которую не удалось перенести, и восстановление, которое не проверило ни одной копии. Папки `.replaced-<UUID>` у S1-mini и `.backup-<UUID>` у модели приватности никакой код не возвращает и не удаляет: каждая может держать полную копию модели (у S1-mini около 0,5 ГБ), пока её не удалят вручную. `ParakeetArchiveInstaller.swap`, `restorePrevious` и `discardPrevious` вызывающих не имеют ни у нас, ни в upstream, поэтому основой не служат. Остаются три копии обёртки загрузки (`downloadArtifact` поверх `ProgressiveFileDownloader`); классификация конечной точки размазана по `LLMClient` в 15 ветках.
- **`FileTranscriptionService.transcribeFile`:** 314 из 630 строк диффа только пробельные из-за обёртки тела в замыкание. Использовать уже применяемый в проекте приём `…Bound`. Сделано в волне 3a: тело перенесено в `private func transcribeAdmittedFile` с отступами upstream (`baf103cda`), `FileTranscriptionStatus` и помощники экспорта вынесены в `FileTranscriptionService+Pichi.swift` (`09433bcab`); комментарий о коротких файлах и текст предупреждения о пустом результате снова совпадают с upstream.
- **Потоковые ответы `LLMClient` исправлены частично (волна 3b):** кадр ошибки после HTTP 200 завершает поток ошибкой `httpError`, в том числе кадр, в котором кроме `error` есть `choices` (`0bf5205ee`, `8070a0c61`); явный `"error": null` ошибкой не считается (`0f70d11a9`); пауза между повторами прерывается отменой. Открыто: `finish_reason` в потоке не читается, и повтор после первого уже отданного фрагмента не запрещён, поэтому рассуждение Command Mode может сохраниться дважды. Как кандидат для upstream правка пока неполна.
- **Полный хеш S1-mini пропускается частично (волна 3b, `d3f7d755b`):** повторная загрузка в том же процессе не хеширует файл, пока он не изменился, но проверенный отпечаток хранится только в памяти, поэтому предзагрузка при старте приложения по-прежнему читает весь файл 484 МБ при каждом запуске. Дальше: сохранять отпечаток файла в квитанции установки.
- Политика резидентности Ollama (держать модель загруженной) противоположна upstream-политике выгрузки по простою. Нужно продуктовое решение (вопрос владельцу text-llm-providers-04: закрепление `keep_alive: -1`); при выборе конечной аренды поправить абзац о резидентности в [локальных текстовых моделях](local-text-models.md).

### Хранение, аккаунт, публикация, приватность

- Возврат `Keys` и разбор «склада» `SettingsStoreMeetingPreferences.swift` (около 300 из 354 строк перенесены из шести мест upstream) выполнены в волне 3a (`88116e620`, `5e3f22582`).
- Одно имя уведомления `"SettingsStore.privateProfileWillChange"` объявлено дважды и отправляется дважды за переход.
- `PrivateProfileStorage.isReadable(_:)` существует, но 15 копий выражения остались инлайном (12 в upstream-файлах); в этом PR заменены две.
- Четыре хелпера одиночной записи Keychain с разошедшимся маппингом ошибок, пять HTTP-клиентов с одинаковыми делегатом и сессией, два одинаковых парсера `Retry-After`, опрос раз в 20 мс в `PichiCloudPublicationActivation` там, где можно подписаться.
- Код аккаунта и облачной публикации (`Sources/Fluid/Account`, `Services/CloudPublication`) есть только у Pichi, поэтому исправления в нём расхождения с upstream не добавляют. С волны 3b защищённый запрос legacy-транспорта читает только право целевого рабочего пространства (`account(validatingWorkspace:editable:)`, `7f8f028b9`), а вход, восстановление и выбор по-прежнему читают все права; первый защищённый запрос после ожидания без сети перечитывает все права (`ba5372732`). Вопрос 07b решён 2026-12-12 (вопрос владельцу 31): защищённый запрос и проверка после возврата сети не пишут в Keychain и не вызывают `UserDefaults.synchronize()`, если сохранённый конверт отличается только временем проверки, ничего не ждёт сохранения, сессия не ждёт защищённых данных и восстановление разрешено. Изменённые данные по-прежнему сохраняются, а неудачное сохранение изменённых данных останавливает запрос.
- «Legacy»-вход не мёртвый: это текущий вход Pichi; OIDC никуда не сконфигурирован. Выбор между ними продуктовый.

### Desktop UI, тема, бренд, локализация

- Шесть upstream-файлов, на типы которых никто не ссылается, были перекрашены и переведены без эффекта; **возвращены к upstream в этом PR**.
- 78 обёрток `PichiLocalization.text("литерал")` внутри SwiftUI-инициализаторов не нужны: SwiftUI сам разрешает литералы через окружение. 211 замен `.foregroundStyle(.secondary)` на токены палитры можно заменить одной иерархической установкой цвета в корне темы. Обе правки возвращают сотни строк к upstream, но требуют проверки отображения на Mac.
- Около 1 500 строк downstream-типов лежали внутри upstream-файлов (`MeetingLiveCaptionBubbles.swift`, проекции, новые шаги онбординга); два upstream-типа были переименованы, чтобы освободить место для обёрток. В волне 3a (2026-12-09) вынесены типы `MeetingLiveCaptionBubbles.swift` и проекций, а имена upstream возвращены: обёртки теперь называются `FileTranscriptionProfileHost` и `MeetingSummaryWorkflowView`; шаги онбординга не переносились.
- `ToolbarAppearanceTrace` (186 строк) включался только вручную, ключом настроек `FluidDebugToolbarAppearanceTraceEnabled` (ни код, ни сценарии его не выставляли), но формировал данные при каждом вычислении `body`. Удалён в волне 3a (`dc9597723`).
- `PichiLocalization` частично повторяет выбор локализации Foundation; оценить `LocalizedStringResource` за тем же фасадом.

### Мобильное приложение

- Ядро общее: iOS использует те же координатор, конвейер, реестр, хранилища и `MeetingCaptureControlling`; параллельного конвейера нет. Это хорошо.
- На ревизии разбора в upstream-файлы было добавлено 53 платформенные директивы в 17 файлах, включая 423-строчную UIKit-таблицу в `MeetingLiveCaptionBubbles.swift`. В волне 3a (`bb72e0c16`) таблица вынесена в iOS-файл `MeetingNativeCaptionTable.swift`.
- Политика облачных действий общая для desktop и mobile с волны D (решение 32, mobile-03, см. «Найдено попутно»); тексты ошибок аккаунта с 2026-12-22 берутся только из каталога строк. Снимок конфигурации захвата строится дважды: запуск из строки меню на desktop с волны 3b берёт недостающий язык из `MeetingTranscriptionSetupDraft`, как окно встречи (`af2d3df3e`, проверка `e45014d4f`), а mobile (`MobileApp.swift`) по-прежнему строит снимок отдельно; общий помощник языка не сделан (mobile-08 исправлен частично).
- В десяти UI-тестах скопирован помощник скриншотов, в интеграционных тестах по шесть одинаковых заглушек.

### Тесты, инструменты, документация

- Сама техника standalone-проб пришла из upstream, но пропорции перевёрнуты: downstream-слой (около 53 тыс. строк) больше наших XCTest-добавлений (около 29,5 тыс.). Извлечение исходников реализовано заново 23 раза, 10 драйверов вне реестра, 5 из них никем не вызываются.
- В upstream-раннеры подсажены downstream-кейсы (`run_command_model_catalog_tests.sh` вырос с 22 до 335 строк).
- 34 из 59 документов в `docs/development` не имеют входящих ссылок; шесть датированных журналов доказательств и скриншоты к ним лучше держать в описании PR или локальном хранилище.
- `.gitignore` по умолчанию запрещает `docs/` и `scripts/` и разрешает файлы по одному; список уже разошёлся с отслеживаемыми файлами.

## Что сделано в этом PR

Каждый коммит атомарен и может быть откачен отдельно.

| Коммит | Что | Строки | Проверка |
| --- | --- | --- | --- |
| `Return speech model settings…` | `SpeechModel`, языковое расширение и `CohereLanguage` возвращены в `SettingsStore.swift` на места upstream; локальная пара `#endif`/`#if os(macOS)` сохраняет компиляцию для обеих платформ; `import FluidAudio` вынесен из macOS-блока; удалён `SettingsStoreSpeechModels.swift` | −9; дифф `SettingsStore.swift` с upstream: 2 035 → 1 244 строк, файл на 1 047 строк исчез | баланс `#if`, отсутствие коллизий имён, маркеры проб, перегенерация iOS-проекта |
| `Remove a repeated meeting backend check…` | лишняя валидация в `MeetingProviderBackedBackend`, неиспользуемая роль диагностики, doc-комментарий возвращён на `MeetingBackendDescriptor` | −1 | цепочка вызовов, поиск |
| `Remove dead meeting display helpers…` | `displayRows`, `displayTitleIncludesStart` и тесты только на них; два доказуемо пустых повтора `validateSpeakerProcessingMode` | −44 | поиск, границы срезов проб |
| `Delete unreferenced prototypes…` | `Prototypes/MeetingsUnifiedUX`, `Prototypes/iPadMeetingConcepts`, два одноразовых скрипта, две никем не компилируемые пробы, исторический документ, устаревший счётчик в `codex.md` | −4 476 | поиск по CI, `check.sh`, реестру, проекту, документам |
| `Return relocated meeting declarations…` | `MeetingAudioRetentionPolicy` дословно возвращён в `MeetingModels.swift`; возвращена формулировка upstream-комментария; `groundedConfiguration` вынесен из upstream-файла | −1 | тело enum совпадает с upstream байт в байт; проба поддерживает и старый baseline-режим |
| `Reuse upstream helpers…` | две копии SHA-256 заменены на upstream `ParakeetArchiveInstaller.sha256(of:)`; дубль `revealDictionary`; две инлайн-копии `isReadable` | −27 | эквивалентность, изоляция `nonisolated`, пробы |
| `Remove dead account and history members…` | `scopeIdentifier`, мёртвый путь ожидания записей истории, три комментария на своих местах, upstream-текст комментария | −19 | поиск, маркеры проб |
| `Restore six unused upstream views…` | шесть файлов совпадают с upstream; мёртвые `customImage` | +186 (−274 строки диффа с upstream) | нет ссылок на типы ни у нас, ни в upstream; API совместимы |
| `Drop redundant mobile gates…` | обёртка `#if os(macOS)` вокруг всего `ASRService.swift`, повторная проверка в `exportAudio`, неиспользуемое условие `MOBILE` | −5 | состав iOS-таргета, перегенерация проекта |

Итог ветки относительно текущего `main` (`788f26c6`, после слияния PR #85): 80 файлов, +1 599 / −5 758 строк, из них около 240 добавленных строк приходятся на этот документ. Upstream-файлов, отличающихся от upstream, стало на шесть меньше (404 → 398), суммарный дифф с upstream в `Sources/` уменьшился примерно на 2 260 строк.

## Сокращение собственного кода (2026-12-22)

Проход по файлам `Sources`, которых нет у родителя, на базе `490383a6b`. Удалялось только то, на что поиск по всему репозиторию (тесты, пробы, скрипты, проект Xcode, строковые ссылки) не нашёл обращений или до чего нельзя дойти в приложении. Одна тема на коммит. Итог: `Sources` короче на 2 177 строк Swift (+967 / -3 144), тесты на 422, каталог строк на 357.

- **Недостижимые экраны.** На iPhone и iPad убраны экраны платного разбора: сервис там всегда создаётся с `savesDraftsOnly`. Вместе с ними ушли выбор сотрудника и критериев в сервисе публикации, два разрешённых для него запроса и 21 ключ каталога. Записи очереди, где такой выбор уже сохранён, доставляются как раньше.
- **Разовая диагностика.** Проба плана вычислений Core ML, пробный показ Live Activity, отладочная запись событий захвата на iPhone, журнал строки субтитров и счётчики длины черновика.
- **Пути, которыми пользовались только тесты.** Собственный таймер и слушатель клавиш наблюдателя кнопки микрофона, живая защита текста без источника расшифровки, простой текст сводки, строка словаря, лишние обёртки.
- **Одна копия вместо нескольких.** Загрузка закреплённых моделей, пауза `Retry-After`, проверки очереди публикации, чистые участки голоса владельца, поиск пропуска записи, порядок слов в абзацах чтения, подготовка попытки в памяти, загрузка логотипа, настройка встречи для разных моделей, тексты ошибок аккаунта и статусов облака.
- **Оставлено намеренно.** Чтение старых отпечатков распознавания голоса, форматов очереди и сохранённых записей; проверки приватности и согласий; журналы, которые попадают в отчёт поддержки.

Осталось решить владельцу: вход через OIDC (не включён ни в одной сборке, больше 1 000 строк), импорт GigaAM в ONNX (около 500 строк), правила выгрузки моделей Ollama, два прежних поколения опознания при чтении в `MeetingStreamingProtectedWordTail.swift` (около 300 строк кода и 300 строк тестов; мешает обещание повтора старых попыток в [meeting-speaker-attribution.md](meeting-speaker-attribution.md)).

## Что сознательно не сделано

- **Неиспользуемый API во вендорном `Nemotron3/`:** вендорный код должен оставаться сравнимым с источником.
- **Запись устаревшей настройки `pichiGigaAMModelDirectory`:** возможна совместимость при откате версии; выигрыш одна строка.
- **`MeetingSharePayload.includesAudio`:** ревью сочло свойство «только записываемым», но его читают пять тестовых проверок.
- **Удаление «неиспользуемых» ключей каталога:** сканирование нашло около 250 кандидатов, но как минимум один ложный («Ocean» строится во время выполнения: `PichiLocalization.text(tint.rawValue.capitalized)`), и 312 вызовов передают нелитеральный ключ. Без аудита динамических ключей можно потерять русские строки.
- **Возврат `Keys` и `SettingsStoreMeetingPreferences.swift`:** две пробы компилируют или читают эти файлы; их нельзя запустить в облаке. Шаблон перемещения проверяется в этом PR на `SpeechModel`. Выполнено в волне 3a (`88116e620`, `5e3f22582`) вместе с правкой проб.
- **Осознанные отступления волны 3a:** у 15 членов upstream-типа `MeetingLiveBubbleScrollList` снят `private`, из них три строки upstream (`theme`, `reduceMotion`, `isPinnedToBottom`), чтобы расширение в `MeetingLiveTranscriptViews.swift` читало их из другого файла; `performStart` в `MeetingCaptureEngine.swift` принимает 15 параметров, три из них `inout`; перенесённые принудительные развёртки в `MeetingPendingSpeech.swift` и `MeetingNativeCaptionTable.swift` помечены отключением SwiftLint, потому что проверка изменённых строк не распознаёт перенос.
- **Осознанные отступления второго круга волны 3a (2026-12-09):** в `MeetingTranscriptExporter.swift` у upstream-функций `resolvedSpeakerID` и `resolvedAliasID` снят `private` (их вызывает `MeetingTranscriptReadingParagraphs.swift`); в `AutomaticDictionaryCorrectionOverlay.swift` снят `private` у upstream-типа `AutomaticDictionaryCorrectionOverlayView` (его использует `AutomaticDictionaryCorrectionOverlay+Pichi.swift`); `ContentView.swift` создаёт `FileTranscriptionProfileHost(` вместо `FileTranscriptionView(`, потому что обёртка задаёт `.id(...)` всему вью и пересоздаёт его состояние при смене профиля; `MeetingSessionCanvases.swift` создаёт `MeetingSummaryWorkflowView(`. Ожидаемые конфликты следующего обновления: `FileTranscriptionView.swift` (редизайн upstream #1425), `SpeechModelInstallationSnapshot.swift` (случай gigaam и члены `libraryMetadata`), `MeetingModelResidencyCoordinator.swift`, `ModelRepository.swift` (наши `session` и `connectionOptions` рядом с upstream-параметром `imageSupport`). Промежуточные коммиты слияния `d81b9664f`, `9399dab58` и `5f22b2f60` содержат по два определения мобильных объектов в `project.pbxproj` (следствие `merge=union`), проект исправлен в `1eebdebf5`; для поиска по истории мобильную цель на этих трёх коммитах собирать нельзя.
- **Осознанные отступления волны 3b:** `LLMClient.swift` +6/-1 (кадр ошибки после HTTP 200 завершает поток ошибкой `httpError`, явный `"error": null` ошибкой не считается, пауза между повторами `try await Task.sleep` уважает отмену; оба изменения стоит предложить upstream; `0bf5205ee`, `0f70d11a9`, `8070a0c61`); `MeetingSessionCoordinator.swift` +16/-1 внутри Pichi-замыкания `retryProcessing` (один перезапуск с сохранённого аудио, только если есть рабочее состояние продолжения, по образцу upstream-сброса устаревшего `checkpoint.json`; `f6ff2b306`, `7902dbb96`); `AppServices+MeetingMenuBar.swift` +2/-1 (недостающий язык из `MeetingTranscriptionSetupDraft` вместо литерала upstream `"en"`; `af2d3df3e`); `BackupService.swift`: `let settings` стал `var settings` в `AppBackupDocument`, чтобы помощник удаления ключей копировал документ и новые поля upstream проходили без изменений (`6f471fc97`); `project.pbxproj` +4/-2 (сгенерированное членство iOS для `PichiStagedModelDirectory.swift`). Новые тесты волны лежат в Pichi-файлах под `Tests/FluidDictationIntegrationTests/Features/`; upstream-файлы тестов не изменены.
- **Перенос `pichi-icon.svg` и `pichi-mark.svg` из бандла:** подходящей папки для собственных исходников бренда нет, выигрыш мал.

## Возврат вида родителя, 2026-12-22

Сверка изменённых родительских файлов `Sources/` с `39b49777b`. Поведение не менялось, кроме одного места: запуск команды терминала при пустом буфере возвращает `EINVAL`, а не падает.

- **Сделано** в файлах, которые не меняют 19 свежих коммитов родителя: наши типы вынесены из `TerminalService`, `LLMClient` и `SimpleUpdater` в `+Pichi.swift`; вид родителя вернулся в `LLMClient`, `MeetingAECStreamJoiner`, `MeetingBackendEvidence` и подсказки с готовым литералом в пяти файлах интерфейса.
- **Ждёт слияния с родителем**: экраны встреч и координатор, `ContentView`, `WelcomeView`, `SettingsView`, `ASRService` и другие файлы, которые это слияние меняет.
- **Как не раздуть расхождение снова.** Обёртку вокруг тела родителя ставить в отдельную функцию, а не сдвигать тело. Перевод и имя программы подставлять в общей строке настроек, а не в каждом вызове. Подсказкам и подписям с литералом перевод даёт сам SwiftUI, обёртка `AppLocalization.text` им не нужна.

## План следующих PR

Порядок выбран по соотношению «меньше расхождения с upstream» к риску. Каждый шаг требует сборки на Mac.

**1. Механический возврат к upstream (низкий риск, сборка и затронутые пробы):**
- Сделано в волне 3a: `Keys` возвращён в `SettingsStore.swift`, собственные ключи в `SettingsStore+PichiKeys.swift` (`88116e620`); блоки `SettingsStoreMeetingPreferences.swift` возвращены на места upstream, собственный код в `SettingsStore+PichiPreferences.swift` и `SettingsStore+MeetingRecordingPreferences.swift` (`5e3f22582`); пробы перенацелены в тех же коммитах.
- Сделано в волне 3a (`54d2fa573`): `MeetingPersistenceValidation.swift` возвращён в `MeetingModels.swift`.
- Убрать переиндентацию: Paste Last в `ContentView`. В волне 3a выполнено для `MeetingCaptureEngine.start()` (`86ffea094`): тело вынесено в приватную `performStart` с исходными отступами; и для `FileTranscriptionService.transcribeFile` (`baf103cda`): тело вынесено в `private func transcribeAdmittedFile` с отступами upstream.
- Вынести downstream-типы из upstream-файлов: остаются бэкенд встреч, около 1 300 добавленных строк (1 192 в `MeetingProductionParakeetNemotronRuntime.swift`, в основном члены upstream-класса `MeetingParakeetNemotronRuntime`, и 142 в `MeetingLiveModels.swift`), и типы новых шагов онбординга (например, `FluidOnboardingMotion`, `FluidOnboardingReveal`, `FluidOnboardingLight` в `OnboardingComponents.swift`); пробы и `shared-sources.txt` править в том же изменении. Частично сделано в волне 3a (2026-12-09). Первый круг: `MeetingPendingSpeech.swift` и `MeetingRecordingClock.swift` (из `MeetingLiveModels.swift`), `Backend/MeetingPCMIdentityState.swift` и `Backend/MeetingPCMRuntimeDiagnostics.swift` (из `MeetingProductionParakeetNemotronRuntime.swift`), `MeetingLiveTranscriptViews.swift` и `MeetingNativeCaptionTable.swift` (из `MeetingLiveCaptionBubbles.swift`), `MeetingMultiTrackCaptureTee.swift` и `PichiMeetingCaptureExtensions.swift` (из `MeetingCaptureEngine.swift`), `MeetingAudioRecordingJournal.swift` (из `MeetingAudioChunkLedger.swift`), `MeetingMicrophonePrivacyTiming.swift` (из `MeetingMicrophoneCapture.swift`; удалён 2026-12-12 вместе со старым поколением логики заглушения). Второй круг: блок чтения `MeetingTranscriptExporter` в `MeetingTranscriptReadingParagraphs.swift`, сессия воспроизведения в `MeetingPlaybackAudioSession.swift`; из UI вынесены `HistoryPrivateProjection.swift`, `MeetingViewPrivateProjection.swift`, `MeetingStorageStatus.swift`, `MeetingSessionCanvases+Pichi.swift`, `AutomaticDictionaryCorrectionOverlay+Pichi.swift`; из `TranscriptionHistoryStore.swift` вынесен `Persistence/SourceTranscriptCorrection.swift`; из ASR вынесены `TranscriptionProvider+Pichi.swift`, `MeetingIdlePreparedResource.swift`, `SpeechModelLibraryMetadata.swift`, `WhisperDiagnostics.swift`, `AppleSpeechRecognitionOperation.swift`, `ParakeetSpeechModelCatalog+Pichi.swift`; `InstallationAnalytics` в `Analytics/InstallationAnalytics.swift`. Намеренно оставлены на месте: `loadMeetingTranscript` (метод приватного расширения `View` в `MeetingSessionCanvases.swift`), `MeetingStoredTranscriptRows`, `MeetingRecoveryTranscript` (используют приватный `MeetingParagraphText`), `HistoryDictionaryCorrectionSheet`, `FileTranscriptionDropRequest`, `installedArtifactFingerprint`, `WhisperNativeModelTransfer`; члены установки в `AnalyticsDatabase.swift` и `AnalyticsEvent.swift` ждут решения владельца (upstream #1459 переписывает эти файлы). `FileTranscriptionSearchReveal` является upstream-типом и остаётся на месте.
- Сделано в волне 3a: upstream-имена `FileTranscriptionView` (`b7e3ccc71`) и `MeetingSummaryView` (`664990724`) возвращены; обёртки называются `FileTranscriptionProfileHost` (в одном файле с `FileTranscriptionPrivateProjection`) и `MeetingSummaryWorkflowView`, ключ AppStorage прежний. Также возвращены вложенный `ParakeetSpeechModelCatalog.PerformanceRatings` (`typealias SpeechModelPerformanceRatings` лежит рядом с единственным пользователем, в `SpeechModelLibraryMetadata.swift`) и многострочная сигнатура `fetchModels`.
- Удалить мёртвые пути: iOS-трассировку захвата. Идентификация по окнам PCM, ограничения PCM-допуска и `ToolbarAppearanceTrace` удалены в волне 3a (`61e653097`, `cc5bf00c9`, `dc9597723`).

**2. Консолидация обвязки (средний риск):** одна обёртка загрузки закреплённых артефактов для трёх хранилищ (публикация уже общая, `PichiStagedModelDirectory`); один `AdmittedCaptureSlot` для провайдеров; один хелпер Keychain; одна база HTTP-клиента и один парсер `Retry-After`; одна точка выбора протокола в `LLMClient`; владение задачами проекций через `PrivateProfileOperationOwner`; общие тестовые хелперы (`Gate`, `waitUntil`, заглушки mobile).

**3. Швы и вклад в upstream (максимальное сокращение):**
- Предложить в `transcribe-cpp-swift` привязку `runWhisper` и удалить `Vendor/TranscribeCpp` (−2 957 строк).
- Обсудить с upstream слой локализации (`String(localized:)` или фасад): после принятия исчезнет большая часть 1 381 строки обёрток.
- Цвета текста в корне темы вместо 211 точечных замен; подстановка имени бренда при сборке дистрибутива вместо `AppBrand.text` в upstream-вью, если импорт бренда во время работы нужен только для демо.
- Заменить вендорный `Nemotron3/` обновлением FluidAudio, когда upstream примет нужную версию.

**4. Тесты:** новые тесты только в XCTest; пробы, которые компилируют файлы целиком, перенести в XCTest; не проверять текст исходников; реестр проб строить по файлам на диске; выбрать судьбу десяти непривязанных драйверов (зарегистрировать или удалить вместе с их пробами); подключить к `check.sh` пять переносимых тестов, которые сейчас никто не запускает. Состояние на 2026-12-09: кейсы `Tests/Standalone/GigaAMDictionaryLexicalEvidenceTests.swift` и `GigaAMEncoderDictionaryTests.swift` перенесены в `Tests/FluidDictationIntegrationTests/Features/Dictation/GigaAMDictionaryCacheIdentityXCTests.swift` (шесть тестов), исходные файлы удалены; удалён не компилировавшийся `Tests/meeting_streaming_protected_word_tail_probe.py`. Пять файлов, которые собирал только он (`MeetingStreamingProtectedWordTailTests.swift`, `MeetingKnownSpeakerRegistryTests.swift`, `MeetingVoicedSpeakerAdmissionTests.swift`, `MeetingStreamingTranscriptStateTests.swift`, `MeetingProvisionalSpeakerIdentityTests.swift`, около 2 900 строк и 570 проверок), не компилируются с `398a38028` (2026-11-06) и не входят ни в один прогон; их предметы живые и покрыты XCTest лишь частично, поэтому их нужно перенести в XCTest, а не удалить. Upstream-фикстура `Tests/Standalone/DictionaryFieldDictationHarness.swift` не собирается ни одним прогоном ни у нас, ни в upstream и остаётся как у upstream. Незарегистрированные upstream-скрипты `scripts/test_history_presentation.sh` и `scripts/test_stats_snapshot.sh` не компилировались уже на `085a50d85` и намеренно не правились. `scripts/dev/test-prepared-streaming-runtime.sh` падал по прежней причине (в его срезе `ASRWordTiming` не было `ASRWordTimingProvenance`); он починен в `3d3591a33` и с тех пор входит в реестр проб и в прогон.

**Продуктовые решения, которые снимают код:** OIDC против текущего входа Pichi; отказ от импорта ONNX/Core ML для GigaAM (около 500 строк); политика резидентности Ollama против upstream-выгрузки по простою; допуск grounded-сводок в облачном режиме; обратная совместимость заголовков 30 октября; датированные журналы доказательств в `docs/`; список разрешений в `.gitignore`; артворк FluidVoice в каталоге ассетов.

## Правила, чтобы форк не разрастался снова

Исторические рекомендации этого разбора, а не отдельная действующая политика. Их устойчивые принципы консолидированы в [AGENTS.md](../../AGENTS.md), [тестировании](testing.md) и [рабочем процессе](agent-workflow.md). Формулировка про XCTest относится к тестам поведения приложения; переносимые инструменты проверяются своими unit-тестами. Планы миграции старых проб ниже не означают, что миграция уже выполнена.

1. **Upstream-объявления остаются там, где их держит upstream.** Не выносить upstream-тип или член в новый файл ради iOS, `fv-serve` или пробы; закрывать платформенные члены на месте через `#if os(macOS)`.
2. **Новое поведение входит через шов, а не через правки по всему upstream.** Одна регистрация, одно соответствие протоколу или один файл расширения на функцию. Если функции нужно больше нескольких upstream-файлов, сначала описать шов.
3. **Один механизм на тему.** Язык через String Catalog и один помощник; имя продукта через одну подстановку; область приватного профиля через один резолвер. Не добавлять второй вариант помощника ради одного места вызова.
4. **Тесты живут в XCTest.** Не добавлять новые `Tests/run_*.sh`, компилирующие отдельные исходники, и никогда не проверять текст исходного кода (маркеры, комментарии, раскладку).
5. **Удалять вместо того, чтобы обкладывать.** Если исправление заменяет подход, старый путь удаляется в том же PR. Новый флаг, обёртка или повтор требует фразы, почему нельзя изменить прежний.
6. **Доказательства не документация.** Прогоны, скриншоты, тайминги и журналы проверок идут в описание PR или игнорируемое локальное хранилище; `docs/development/` хранит долговечные документы и по одному отчёту на синхронизацию.
7. **Общее отдавать в upstream.** Слой локализации, небольшие API в `transcribe-cpp-swift`, исправления общих ошибок (например, переписанный `TerminalService` чинит реальные upstream-дефекты). Каждое принятое изменение навсегда убирает часть диффа.

## Проверка на Mac

В отдельном worktree на ветке этого PR:

```bash
bash scripts/dev/check.sh
bash scripts/dev/macos.sh build
bash scripts/dev/macos.sh regression
bash scripts/dev/mobile.sh build-for-testing
bash scripts/dev/standalone-regression.sh
```

49 из 106 зарегистрированных проб ссылаются на изменённые файлы, поэтому нужен полный прогон; список для быстрого повторного прогона приведён в описании PR. Незарегистрированные `scripts/dev/test-*.sh`, читающие изменённые файлы, проверены вручную по их маркерам. Быстрая ручная проверка: выбор и описание моделей распознавания в настройках и онбординге (включая GigaAM), языки Whisper и Cohere, генерация grounded-сводки встречи, проверка хеша при загрузке S1-mini и отпечатка модели Whisper, пункт меню «Словарь», поиск по истории при смене профиля, экспорт аудио встречи на iPad.

## Независимое ревью

Итоговые коммиты кода проверены отдельным автоматическим ревьюером на `d1aac203` (последний коммит с документами не меняет код). Блокеров нет, все девять коммитов кода признаны безопасными для macOS и iOS: баланс `#if` и набор объявлений `SettingsStore.swift` сверены отдельным препроцессором для обеих платформ, `update-mobile-project.py --check` проходит на каждом коммите, изменённая проба смоделирована и даёт тот же Swift-код. Уточнения по итогам ревью:

- Сообщение коммита про `MeetingAudioRetentionPolicy` неточно: `fv-serve` компилирует `MeetingModels.swift`, но раньше не компилировал отдельный файл enum, теперь компилирует и его. Это безопасно: enum зависит только от Foundation и нигде не объявлен повторно.
- `ParakeetArchiveInstaller.sha256(of:)` проверяет отмену перед каждым чтением, а удалённая копия в `WhisperProvider` проверяла после чтения. Если задачу отменят во время последнего блока, отпечаток теперь завершится `CancellationError`, а не значением. Вызов идёт внутри `runBlocking` сразу после `checkCancellation()`, формат результата прежний.
- Удалённые `DictionaryLexicalEvidenceTests` и `PhysicalProductionObservationScheduleTests` никем не запускались, но проверяли живой код. Предмет первого покрыт `PichiGigaAMIntegrationTests`; для `PhysicalProductionObservationSchedule` нужен XCTest в рамках пункта 4 плана.
- Шесть восстановленных upstream-вью содержат upstream-тексты («Fluid Intelligence»), глиф «F» и исходные цвета. Пока на них никто не ссылается, это не видно; при синхронизации проверять, не начал ли upstream их использовать.

## Найдено попутно

- `Tests/test_physical_ui_smoke_observation.py` падает на `main` (`test_every_recording_query_is_behind_the_schedule` ждёт `presentationDone.exists`); `check.sh` его не запускает.
- Интерполированные строки передаются как ключи каталога и поэтому никогда не переводятся: `PrivateAISettingsController.swift` («Fluid Intelligence backend changed to \(…)»), `SimpleUpdater.swift`, `FeedbackClient.swift`.
- Grounded-сводки: нет проверки `PrivateProfileStorage.acceptsNewWork` перед запуском; заголовок входит в отпечаток, поэтому переименование скрывает сводку (upstream намеренно исключает заголовок). Эксклюзивная аренда в облачном режиме снята в волне 3b (`f802b2625`): сводка с адресом вне loopback берёт только `MeetingSummaryActivityCoordinator.withRemoteSummary`, как облачные сводки upstream, поэтому диктовка работает и локальные модели остаются загруженными. Локальный сервер (loopback) по-прежнему берёт `withSummary` и эксклюзивную резидентность `withMeetingModelResidency`, пока upstream не примет `withSummaryModelResidency` (#1407).
- Политика облачных действий desktop и mobile (mobile-03) решена в волне D (решение 32): одна таблица `PichiCloudPublicationActionPolicy.action(for:now:)` в `PichiCloudPublicationActionPolicy.swift`. Desktop берёт действие из неё через `DesktopCloudPublicationPolicy.action`, iOS через `MobileCloudRecordingControl` и добавляет только представление (лист старой отправки, неактивная «Повторить» до времени запланированного повтора, кнопка оценки рядом с «Обновить»). Тесты обходят все состояния на обеих платформах. «Повторить» показывается только там, где хранилище примет явный повтор: таблица и `PichiPublicationOutboxStore.explicitRetry` читают один признак `PichiPublicationOutboxStore.explicitRetryGate`, в том числе после пятой попытки с задержкой сервера и после перевода часов назад. Каждая причина паузы решена в исчерпывающем `switch` без `default`, новая причина не скомпилируется без решения. Показанный статус пересчитывает действия в момент открытия окна повтора (`nextChange(for:after:)`), по тем же часам, что и хранилище, и снова после перевода системных часов (`NSSystemClockDidChange`). Это проверяют тесты с настоящей панелью Mac и настоящей строкой iOS в окне (`PichiCloudRetryFlowXCTests`, `MobileCloudRetryFlowTests`): «Повторить» появляется при открытии окна без других изменений и не появляется раньше открытия по часам вью. Остаётся: флаг проверки у «Обновить» по-прежнему не различается; паузы проверки (`accountReview`, `permissionReview`, `receiptReview`, `sourceConflict` и другие), которые хранилище примет, кнопки не получают, это вопрос владельцу; mobile по-прежнему не проверяет состояние аккаунта перед сетью так, как desktop.
- Порог качества Whisper Tiny для коротких записей распространяется и на обычную диктовку Tiny, а не только на встречи.
- `MeetingRecoveryTests/testDisablingFluidMeetDuringModelPreparationDoesNotStartCapture` проходит, только пока в домашней папке прогона нет скачанных моделей: тест не подставляет свою проверку наличия моделей на диске, а координатор вызывает `validateRecordingModels` только когда модели выбранного распознавателя на диске не найдены. Он падает (три проверки), если в том же процессе раньше выполнялись тесты из `REAL_MODEL_TESTS`, которые скачивают Parakeet TDT v2; так было и на `085a50d85` при запуске классов `CustomDictionaryManualEntryTests` и `MeetingRecoveryTests` целиком. `scripts/dev/verify` описывает этот отказ и запускает тесты с реальными моделями отдельным шагом со своей домашней папкой, поэтому обычный прогон зелёный. С волны 3b в этот шаг перенесены и два теста, которые запускают английские движки живых субтитров и через настоящий провайдер скачивали Parakeet в основном прогоне (`testCaptureTimingLossKeepsEverySavedTranscriptIncomplete`, `testViewCanvasAndHistoryReloadFollowCoordinatorTerminalStates`), так что тест остаётся в основном прогоне с телом upstream. Передать в него собственный `registeredModelsExistOnDisk` значит изменить тело upstream-теста ради изоляции; по правилу [upstream.md](upstream.md#small-downstream-changes) для этого нужны одобрение владельца и строка в таблице исключений.
- `PrivateProfileStorage.conceal(generation:)` не читает свой аргумент намеренно (решено в волне 3b, без изменения кода): комментарий в `PrivateProfileStorage.swift` объясняет, что сокрытие оставляет поколение источника до фиксации выбора, чтобы повторная очистка дошла до старых кэшированных хранилищ; новое поколение попадает на диск через `persistHiddenMarker`. Все четыре вызова идут из `PrivateProfileService` на главном акторе со своим поколением. Условное сокрытие могло бы только оставить данные читаемыми, поэтому поведение сохраняется; метка аргумента осталась для совместимости вызовов.
- 2026-12-09: тестовый процесс `Pichi Voice Debug` дважды аварийно завершился во время полного прогона XCTest (второй раз в шаге XCTest гейта L2), оба раза во время одного и того же теста: `EXC_BAD_ACCESS` в `_swift_release_dealloc` на главном потоке, когда SwiftUI обновлял замыкание `onReceive` (`SubscriptionView.Subscriber.updateValue()`) в `NSHostingView` (при раскладке или в начале транзакции), пока асинхронный тест ждал; кадров приложения на главном потоке между циклом событий и падением нет. Тест, во время которого это случилось (`PasteDeliveryCoordinatorTests/testDeliveryPostsImmediatelyAndRestoresOriginalClipboard`), окон не создаёт и отдельно проходит три раза из трёх; предыдущий по алфавиту тест того же класса меняет `NotchContentState.shared`, за которым следят вью оверлея (не проверенная зацепка). Три отчёта о таком же падении (освобождение объекта внутри SwiftUI на главном потоке) есть за 2026-12-05, то есть до волны 3a; отчётов рабочего приложения с таким падением на этой машине нет. Предположение о гонке `onReceive` с уведомлениями из фоновых потоков отдельной программой не воспроизвелось; Thread Sanitizer и Address Sanitizer не запускались. Причина не установлена. Гейт XCTest не повторяет, а карантин в `Tests/quarantine.json` здесь не подходит: сам тест не виноват. При таком падении гейт перезапускают один раз и записывают оба прогона (обе квитанции) в описание PR; если падение повторяется, его нужно расследовать сборкой с санитайзером, а не перезапускать дальше.
- Отказанное включение микрофона (волна 3b, `62fb265ae`) публикуется как `.muted`, и индикатор показывает «Mute detected in meeting» и «Mute detected. Microphone recording stays paused until an unmute transition is detected.». На самом деле включение было замечено и отклонено, а наблюдатели публикуют только смену состояния и не пришлют его снова; восстановить запись можно, выключив и включив микрофон в звонке или выключив и снова включив запись микрофона в приложении (`toggleMicrophoneRecording`), но текст этого не говорит. Поведение приватности верное, вводит в заблуждение только текст; его формулировку (в String Catalog на обоих языках) или отдельное представление для этого случая решает владелец.
- Вопросы владельцу после волны 3b: 07b (решён 2026-12-12, вопрос владельцу 31: актуальный сохранённый конверт не перезаписывается ни защищённым запросом, ни проверкой после возврата сети, поэтому запрос проходит при заблокированной Keychain; проверки сохранения при заблокированной Keychain в `AccountLegacySessionTests` теперь задерживают только изменённые данные); mobile-05 (оставлять ли Live Activity прерванной или сбойной записи на экране блокировки, как долго и снимать ли её новой записью); localapi-cli-security-04 (продолжать ли `fluid-serve` хранить свои артефакты или перейти к ограниченной уборке и снять проверки хранения в тестах); text-llm-providers-04 (см. «ASR и текстовые провайдеры»); recent-work-b-01 (предел возраста очереди аналитики и повтор событий установки оставлены без изменений, это политика хранения); повторный полный хеш неоднозначных резервных копий GigaAM (решён 2026-12-12, вопрос владельцу 38: неудача запоминается между запусками, пока кандидаты не изменятся, см. «ASR и текстовые провайдеры»).
- Отложено после волны 3b: опрос очереди публикации (account-cloud-analytics-updater-08) менять после слияния Pichi-AI PR #231 и с проверкой источников пробуждения вне цикла; в Command Mode `finalThinking` откатывается к `thinkingBuffer` (дефект общий с upstream); тест основного прогона `CustomDictionaryManualEntryTests/testSpeechMonitorDeadlineStopsSilenceOnceAndCancelsOldDeadline` один раз скачивает Silero VAD (перенести в `REAL_MODEL_TESTS` или подставить модель), после этого шаг основного XCTest должен падать на строке «Downloading ASR models to» в журнале; проба `history_persistence` один раз завершилась `EXC_BREAKPOINT` в `HistoryPersistenceBoundaryTests.testLegacyImportAcrossBuilds` и прошла при повторе, причина не установлена; проба `meeting_capture_activity` один раз упала под нагрузкой гейта («two-frame right tail resolves inside the unchanged 350ms budget») и прошла отдельно; проба `private_profile_defaults` теперь содержит временную границу стоимости чтения, считать её чувствительной ко времени, если CI её отметит; после слияния upstream `AppPageHost` проверить на Mac, что предзагруженные страницы показываются на языке и в направлении интерфейса (сейчас вложенные хосты их наследуют, desktop-ui-02).

Подробные отчёты подсистем (с номерами строк на `10e8a70d`) хранились в рабочем пространстве ревью и не входят в репозиторий; этот документ содержит их выводы и решения.
