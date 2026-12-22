[English](#release-0-6-0-en) · [Русский](#release-0-6-0-ru)

<a name="release-0-6-0-en"></a>

## English

### What's new

Meetings stay usable right after you stop recording, long transcripts open in pages, and calls in the browser are noticed without extra setup.

- **No waiting after you stop.** The Meetings window no longer locks after a recording. Rename a meeting while it is still being processed, and edit or delete the others right away.
- **Long transcripts in pages.** A long meeting opens in pages with Back and Next, so the window stays responsive. Copy and export still use the full text.
- **Browser calls noticed.** Pichi Voice now suggests recording Google Meet, Zoom, Teams and other calls in your browser, unless you turned this off. To notice a call it checks the address of the active tab and, in Google Meet, the names of buttons and headings. None of this is saved or sent. **Include browser meetings** turns it off.
- **Command Mode protects secrets.** A command that could read keys, passwords, tokens or your shell history asks for permission first, even if it only reads.
- **Dictation during cloud summaries.** While a cloud provider writes a meeting summary, the speech model stays loaded on your Mac.
- **Clear errors from AI providers.** If a provider stops an answer with an error, Pichi Voice shows the error instead of a cut-off text.
- **Two short questions.** After at least a week and five recordings, Pichi Voice may ask how likely you are to recommend it, at most once in 180 days. After a crash it may ask what you were doing. An answer is sent only when you press **Send** and does not depend on the analytics setting. **Not now** closes the question.

### Install

For Macs with Apple silicon and macOS 15 or later. Check for updates in Pichi Voice, or download [**Pichi-Voice.dmg**](https://github.com/Pichi-AI/pichi-voice/releases/download/v0.6.0/Pichi-Voice.dmg) and drag Pichi Voice to Applications.

The app is signed with Developer ID and notarized by Apple. Corresponding source, license notices and checksums are attached. Based on FluidVoice under GPL-3.0.

---

<a name="release-0-6-0-ru"></a>

## Русский

### Что нового

Встречи доступны сразу после остановки записи, длинные расшифровки открываются по страницам, а звонки в браузере определяются без дополнительной настройки.

- **Без ожидания после записи.** Окно встреч больше не блокируется после остановки записи. Встречу можно переименовать, пока она обрабатывается, а остальные сразу исправлять и удалять.
- **Расшифровка по страницам.** Длинная встреча открывается по страницам с кнопками «Назад» и «Далее», и окно не зависает. Копирование и экспорт по-прежнему берут весь текст.
- **Звонки в браузере.** Теперь Pichi Voice предлагает записать звонок в Google Meet, Zoom, Teams и других сервисах в браузере, если вы это не выключали. Чтобы заметить звонок, приложение проверяет адрес активной вкладки, а в Google Meet также названия кнопок и заголовков. Эти данные не сохраняются и не отправляются. Выключить это можно в настройке **Учитывать встречи в браузере**.
- **Command Mode бережёт секреты.** Если команда может прочитать ключи, пароли, токены или историю терминала, приложение сначала спросит разрешение, даже когда команда только читает.
- **Диктовка во время облачной сводки.** Пока сводку встречи пишет облачный сервис, модель речи остаётся загруженной на вашем Mac.
- **Понятные ошибки ИИ-сервисов.** Если сервис прервал ответ ошибкой, Pichi Voice покажет её, а не обрывок текста.
- **Два коротких вопроса.** Не раньше чем через неделю и пять записей Pichi Voice может спросить, готовы ли вы его рекомендовать, не чаще раза в 180 дней. После сбоя приложение может спросить, что вы делали. Ответ уходит только по кнопке **Отправить** и не зависит от настройки аналитики. **Не сейчас** закрывает вопрос.

### Установка

Для Mac с чипом Apple и macOS 15 или новее. Проверьте обновления в Pichi Voice или скачайте [**Pichi-Voice.dmg**](https://github.com/Pichi-AI/pichi-voice/releases/download/v0.6.0/Pichi-Voice.dmg) и перетащите Pichi Voice в «Программы».

Приложение подписано Developer ID и нотаризовано Apple. К релизу приложены исходный код, уведомления о лицензиях и контрольные суммы. На основе FluidVoice под лицензией GPL-3.0.

---

**Changes / Изменения:** #246, #248, #256, #257, #269

**Source / Исходный код:** [v0.6.0](https://github.com/Pichi-AI/pichi-voice/tree/v0.6.0)
