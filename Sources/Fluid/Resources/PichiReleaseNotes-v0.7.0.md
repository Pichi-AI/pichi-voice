[English](#release-0-7-0-en) · [Русский](#release-0-7-0-ru)

<a name="release-0-7-0-en"></a>

## English

### What's new

Meetings have a page of their own with search, notes and names from your calendar, your voice stays in long calls, and Command Mode can look at your screen.

- **All meetings on one page.** Open, rename, export or delete a meeting from one list. Search also finds your notes and the words that were said, not only titles, apps and names.
- **Notes next to the transcript.** Write notes during a recording or later, with headings and lists. Summaries in the **Templates and custom prompt** format use them, and Markdown and JSON exports include them.
- **Names from your calendar.** Connect Apple Calendar, and a recording gets the title of the meeting you joined, while the invite suggests names for the speakers. The calendar is read on your Mac and never changed.
- **Nothing waits for the transcript.** While a meeting is being transcribed, rename it, write notes, open, rename or delete other meetings, or start the next recording. Transcription makes room for the recording and continues by itself. Edit the transcript as soon as it is ready.
- **Your voice in long calls.** In calls longer than about 40 minutes with Bluetooth headphones and the built-in microphone, parts of what you said could be missing. The microphone is now recorded for the whole call.
- **When a recording stops by itself.** Pichi Voice now shows a notification, for example when the microphone disappears. After a call has ended, the recording goes on while people are still talking. Words you dictated before the microphone disappeared are recognized instead of being lost.
- **Browser calls noticed.** Pichi Voice now suggests recording Google Meet, Zoom, Teams and other calls in your browser. You can turn this off in the settings on the Meetings page.
- **What call detection reads.** To notice a call, Pichi Voice checks the address of the active tab and, on pages of supported call services, including Slack and Telegram in the browser, the names of buttons and headings. The address and these names are not sent anywhere. Detailed anonymous analytics, if you have it on, records the call service, whether it was found in an app or a browser, which suggestion was shown and your answer to it. For every meeting recording it also records the recording mode, a range for the length, how recording and each transcription, first or repeated, ended, whether microphone sync with the call was on and working, and whether the microphone was muted in the call or in Pichi Voice. This works in Chrome, Safari, Edge, Arc, Brave, Helium and Yandex Browser. The switch is **Include browser meetings** under **Automation & storage**. If you turned it off before, it stays off.
- **Long transcripts in pages.** A long meeting opens in pages with Back and Next, so the window stays responsive. Copy and export still use the full text.
- **Command Mode can look at your screen.** Ask about what is on the screen or attach an image. Images go to the selected model, which may be a cloud service, only after you allow it. With **Ask before risky commands** on, a command that reads a usual place for keys, passwords, tokens or shell history now asks first too.
- **The right model for meetings.** If the chosen speech model only works for dictation, meetings use another one, named in the settings on the Meetings page together with the languages it knows. Transcribe a saved meeting again in another language, and Pichi Voice uses a model that knows it.
- **Recognition during the recording, also without speaker labels.** With speaker labels off, speech is recognized while you record, so the transcript of a long meeting is ready sooner.
- **Transcribed files in one list.** Search and rename transcripts, open one on a full page and name its speakers. **Save Transcription History** now covers files too: when it is off, the transcript of a file is gone after you quit.
- **Dictation shortcuts your way.** Each shortcut has its own cleanup style and can send the text for you.
- **Dictate into Pichi Voice too.** Speak into meeting notes, your own prompts, Command Mode and feedback, as you do in other apps.
- **Escape stops AI cleanup at once.** Press Escape while AI is working on a dictation: the shortcut is free again right away, and the original text stays in History.
- **Faster and lighter.** The app and its pages open faster: starting no longer rereads all saved audio. Meetings, file transcripts and dictionary words open quicker, and a new meeting title shows right away. The window needs less processor time while a meeting is recorded. Dictionary words you recorded are prepared while you speak, so the first dictation is ready sooner. While a cloud provider writes a meeting summary, the speech model stays loaded for dictation.
- **It tells you why.** Transcribing a meeting again warns that your edits and speaker names are not kept. Floating captions and meeting summaries say why something is missing. If an AI provider stops an answer with an error, the cut-off text is no longer taken for the finished answer.
- **A meeting panel that stays out of the way.** Drag the small panel of a meeting recording to another place or hide it. The recording continues.
- **More room for the content.** Collapse the sidebar to icons. Your dictionary is one list with search, one line per word. In a transcript, the buttons of a paragraph appear when you point at it, and the sources of a summary open from an icon beside the text.
- **Exported audio is whole.** Some meetings lost fractions of a second when exported as M4A. The recording itself was not affected: if its audio is still stored, export it again.
- **Your settings and dictionary are safe.** If macOS stops handing over the settings of a running app, Pichi Voice reads them from their file. Before, it took them for empty, and the next new word could replace the whole dictionary.
- **Two short questions.** After at least a week and five dictations or meeting recordings, Pichi Voice may ask how likely you are to recommend it, at most once in 180 days. After a crash it may ask what you were doing. An answer is sent only when you press **Send** and does not depend on the analytics setting. **Not now** closes the question.
- **Spoken Send may now be off.** The Send Immediately switch is gone: Spoken Send now always sends by itself after a short wait. If you had Send Immediately off, Spoken Send is now off too, so that nothing is sent without you. To use it again, turn on **Spoken Send** in Settings.

### Install

For Macs with Apple silicon and macOS 15 or later. Check for updates in Pichi Voice, or download [**Pichi-Voice.dmg**](https://github.com/Pichi-AI/pichi-voice/releases/download/v0.7.0/Pichi-Voice.dmg) and drag Pichi Voice to Applications.

The app is signed with Developer ID and notarized by Apple. Corresponding source, license notices and checksums are attached. Based on FluidVoice under GPL-3.0.

---

<a name="release-0-7-0-ru"></a>

## Русский

### Что нового

У встреч появилась своя страница с поиском, заметками и именами из календаря, ваш голос не пропадает в долгих звонках, а режим команд может посмотреть на ваш экран.

- **Все встречи на одной странице.** Открывайте, переименовывайте, экспортируйте и удаляйте встречи в одном списке. Поиск находит и сказанные слова, и ваши заметки, а не только названия, приложения и имена.
- **Заметки рядом с расшифровкой.** Пишите заметки во время записи или позже, с заголовками и списками. Они учитываются в итогах формата **Шаблоны и свой запрос** и попадают в экспорт Markdown и JSON.
- **Имена из календаря.** Подключите Календарь Apple, и запись получит название встречи, к которой вы подключились, а приглашение подскажет имена участников. Календарь читается на вашем Mac и никогда не изменяется.
- **Окно не ждёт расшифровку.** Пока встреча расшифровывается, меняйте её название, пишите заметки, открывайте, переименовывайте и удаляйте другие встречи или начинайте новую запись. Расшифровка уступит место записи и продолжится сама. Готовый текст можно сразу править.
- **Ваш голос в долгих звонках.** В звонках дольше примерно 40 минут с Bluetooth-наушниками и встроенным микрофоном могла пропадать часть ваших слов. Теперь микрофон записывается весь звонок.
- **Если запись прервалась сама.** Теперь придёт уведомление, например когда пропал микрофон. Если звонок закончился, а люди ещё говорят, запись продолжается. Сказанное в диктовке до пропажи микрофона распознаётся, а не теряется.
- **Звонки в браузере.** Теперь Pichi Voice предлагает записать звонок в Google Meet, Zoom, Teams и других сервисах в браузере. Выключить это можно в настройках на странице встреч.
- **Что читает определение звонков.** Чтобы заметить звонок, приложение проверяет адрес активной вкладки, а на страницах поддерживаемых сервисов, в том числе Slack и Telegram в браузере, также названия кнопок и заголовков. Адрес и эти названия никуда не отправляются. Подробная анонимная аналитика, если она включена, сохраняет сервис звонка, где он найден, в приложении или в браузере, какое предложение показано и ваш ответ на него. О каждой записи встречи она сохраняет ещё режим записи, примерную длительность, чем закончились запись и каждая расшифровка, первая или повторная, была ли включена и работала ли синхронизация микрофона со звонком и выключался ли микрофон в звонке или в Pichi Voice. Это работает в Chrome, Safari, Edge, Arc, Brave, Helium и Яндекс Браузере. Переключатель **Учитывать встречи в браузере** находится в разделе **Автоматизация и хранение**. Если вы выключили его раньше, он останется выключенным.
- **Расшифровка по страницам.** Длинная встреча открывается по страницам с кнопками «Назад» и «Далее», и окно не зависает. Копирование и экспорт по-прежнему берут весь текст.
- **Режим команд видит экран.** Спросите о том, что на экране, или прикрепите изображение. Изображения уходят выбранной модели, которая может быть облачным сервисом, только после вашего разрешения. Если включено **Спрашивать перед рискованными командами**, разрешение теперь нужно и команде, которая читает обычные места хранения ключей, паролей, токенов или историю терминала.
- **Модель для встреч подбирается сама.** Если выбранная модель умеет только диктовку, встречи распознаёт другая, она названа в настройках на странице встреч вместе с языками, которые знает. Чтобы распознать готовую встречу заново на другом языке, Pichi Voice возьмёт модель, которая его знает.
- **Распознавание во время записи и без меток говорящих.** Если метки говорящих выключены, речь распознаётся прямо во время записи, поэтому расшифровка длинной встречи готова раньше.
- **Расшифровки файлов в одном списке.** Ищите и переименовывайте расшифровки, открывайте их на всю страницу и подписывайте участников. **Сохранять историю распознавания** теперь действует и на файлы: если настройка выключена, расшифровка файла пропадёт после выхода из приложения.
- **Сочетания для диктовки под себя.** У каждого сочетания свой стиль обработки, и оно может само отправить текст.
- **Диктовка и внутри Pichi Voice.** Наговаривайте заметки встреч, свои промпты, вопросы в режиме команд и отзывы так же, как в других приложениях.
- **Escape сразу останавливает обработку ИИ.** Нажмите Escape, пока ИИ обрабатывает диктовку: клавиша сразу свободна, а исходный текст остаётся в истории.
- **Быстрее и легче.** Приложение и его страницы открываются быстрее: при запуске оно больше не перечитывает весь сохранённый звук. Встречи, расшифровки файлов и слова словаря открываются быстрее, а новое название встречи видно сразу. Во время записи встречи окно меньше нагружает процессор. Слова словаря, записанные вашим голосом, готовятся, пока вы говорите, поэтому первая диктовка готова раньше. Пока итоги встречи готовит облачный сервис, модель речи остаётся загруженной для диктовки.
- **Приложение объясняет почему.** Перед повторной расшифровкой встречи оно предупреждает, что ваши правки и имена участников не сохранятся. Плавающие субтитры и итоги встречи подсказывают, почему чего-то нет. Если ИИ-сервис прервал ответ ошибкой, обрывок текста больше не считается готовым ответом.
- **Панель записи встречи не мешает.** Перетащите её в другое место или скройте. Запись продолжится.
- **Больше места.** Боковую панель можно свернуть до значков. Словарь стал одним списком с поиском, по строке на слово. В расшифровке кнопки абзаца появляются, когда вы наводите на него указатель, а источники в итогах встречи открываются по значку рядом с текстом.
- **Экспорт аудио без пропусков.** У некоторых встреч в файле M4A пропадали доли секунды. Сама запись не пострадала: если её звук ещё хранится, экспортируйте его ещё раз.
- **Настройки и словарь не пропадут.** Если macOS перестала отдавать работающей программе её настройки, Pichi Voice прочитает их из файла. Раньше программа считала их пустыми, и следующее новое слово могло заменить собой весь словарь.
- **Два коротких вопроса.** Не раньше чем через неделю и пять диктовок или записей встреч Pichi Voice может спросить, готовы ли вы его рекомендовать, не чаще раза в 180 дней. После сбоя приложение может спросить, что вы делали. Ответ уходит только по кнопке **Отправить** и не зависит от настройки аналитики. **Не сейчас** закрывает вопрос.
- **Голосовая отправка могла выключиться.** Переключателя «Отправлять сразу» больше нет: голосовая отправка теперь всегда отправляет текст сама после короткого ожидания. Если «Отправлять сразу» было выключено, теперь выключена и она, чтобы ничего не ушло без вас. Чтобы вернуть её, включите в настройках **Голосовая отправка**.

### Установка

Для Mac с чипом Apple и macOS 15 или новее. Проверьте обновления в Pichi Voice или скачайте [**Pichi-Voice.dmg**](https://github.com/Pichi-AI/pichi-voice/releases/download/v0.7.0/Pichi-Voice.dmg) и перетащите Pichi Voice в «Программы».

Приложение подписано Developer ID и нотаризовано Apple. К релизу приложены исходный код, уведомления о лицензиях и контрольные суммы. На основе FluidVoice под лицензией GPL-3.0.

---

**Changes / Изменения:** #246, #248, #254, #256, #257, #267, #268, #269, #270, #271, #279, #282, #283

**Source / Исходный код:** [v0.7.0](https://github.com/Pichi-AI/pichi-voice/tree/v0.7.0)
