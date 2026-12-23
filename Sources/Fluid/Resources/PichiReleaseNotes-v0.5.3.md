[English](#release-0-5-3-en) · [Русский](#release-0-5-3-ru)

<a name="release-0-5-3-en"></a>

## English

### What's new

Feedback straight from the app, recovery of a meeting's transcript and calls in the browser.

- **Feedback from the app.** The bug icon and **Feedback** open a form in the app, and your message reaches the team directly. Choose the call service if the report is about a meeting.
- **Meeting recovery.** If live transcription breaks during a meeting, Pichi Voice transcribes the saved audio once after you stop. If that also fails, the text captured so far stays available.
- **Browser meetings on by default** on a new installation. Pichi Voice checks the address of the active tab and, on meeting pages, the names of buttons and headings. None of this is sent anywhere. Existing installations keep their choice in **Include browser meetings**. The recording suggestion names the call service.
- **Anonymous analytics now include errors, crashes and meeting outcomes.** Error and crash codes, which call service was detected, recording length ranges and how processing ended. Never meeting titles, participants, links, transcripts or audio. Detailed anonymous analytics are now on until you turn them off in **Anonymous analytics**.
- **Faster speech model loading.** The GigaAM model is prepared once and reused: later loads take about a second instead of more than 30.
- **Command Mode asks first.** A command is run without asking only if it provably only reads.
- **Recording kept when the text is incomplete,** even if you chose to delete audio after transcription, so it can be processed again.
- **Meeting agent skill renamed** to `pichimeet`. Update it in Integrations; the old `fluidmeet` copy is replaced.
- Some bugs were fixed.

### Install

For Macs with Apple silicon and macOS 15 or later. Check for updates in Pichi Voice, or download [**Pichi-Voice.dmg**](https://github.com/Pichi-AI/pichi-voice/releases/download/v0.5.3/Pichi-Voice.dmg) and drag Pichi Voice to Applications.

The app is signed with Developer ID and notarized by Apple. Corresponding source, license notices and checksums are attached. Based on FluidVoice under GPL-3.0.

---

<a name="release-0-5-3-ru"></a>

## Русский

### Что нового

Отзывы прямо из приложения, восстановление расшифровки встречи и звонки в браузере.

- **Отзыв из приложения.** Значок жука и «Обратная связь» открывают форму в приложении, и сообщение сразу приходит команде. Если отзыв о встрече, выберите сервис звонка.
- **Восстановление встречи.** Если живая расшифровка прервалась во время встречи, после остановки Pichi Voice один раз расшифрует сохранённое аудио. Если и это не получится, уже готовый текст останется доступным.
- **Встречи в браузере включены по умолчанию** на новой установке. Pichi Voice проверяет адрес активной вкладки, а на страницах встреч также названия кнопок и заголовков. Эти данные никуда не отправляются. На уже установленных копиях сохраняется ваш выбор в настройке **Учитывать встречи в браузере**. Предложение записать называет сервис звонка.
- **Анонимная аналитика теперь включает ошибки, сбои и итоги встреч.** Коды ошибок и сбоев, какой сервис звонка определился, диапазон длительности записи и чем закончилась обработка. Названия встреч, участники, ссылки, тексты и звук никогда не отправляются. Подробная анонимная аналитика теперь включена, пока вы не выключите её в окне **Анонимная аналитика**.
- **Модель речи загружается быстрее.** Модель GigaAM подготавливается один раз и используется повторно: следующие загрузки занимают около секунды вместо 30 с лишним.
- **Command Mode сначала спрашивает.** Без вопроса выполняются только команды, которые заведомо только читают.
- **Запись сохраняется, если текст неполный,** даже если выбрано удаление аудио после расшифровки. Тогда его можно обработать ещё раз.
- **Навык агента встреч переименован** в `pichimeet`. Обновите его в разделе «Интеграции», старая копия `fluidmeet` будет заменена.
- Исправлены некоторые ошибки.

### Установка

Для Mac с чипом Apple и macOS 15 или новее. Проверьте обновления в Pichi Voice или скачайте [**Pichi-Voice.dmg**](https://github.com/Pichi-AI/pichi-voice/releases/download/v0.5.3/Pichi-Voice.dmg) и перетащите Pichi Voice в «Программы».

Приложение подписано Developer ID и нотаризовано Apple. К релизу приложены исходный код, уведомления о лицензиях и контрольные суммы. На основе FluidVoice под лицензией GPL-3.0.

---

**Changes / Изменения:** #226, #228, #229, #230, #235, #237, #238, #240, #243, #245, #252, #260, #261, #265

**Source / Исходный код:** [v0.5.3](https://github.com/Pichi-AI/pichi-voice/tree/v0.5.3)
