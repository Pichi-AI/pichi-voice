[English](#release-0-6-0-en) · [Русский](#release-0-6-0-ru)

<a name="release-0-6-0-en"></a>

## English

### What's new

Your voice stays in long calls, meetings no longer wait for the speech model after a recording, long transcripts open in pages, and calls in the browser are noticed without extra setup.

- **Less waiting after you stop.** Rename a meeting while it is still being processed, and rename or delete the others in the list. Edit the transcript as soon as it is ready.
- **Long transcripts in pages.** A long meeting opens in pages with Back and Next, so the window stays responsive. Copy and export still use the full text.
- **Browser calls noticed.** Pichi Voice now suggests recording Google Meet, Zoom, Teams and other calls in your browser. You can turn this off in the settings on the Meetings page.
- **Your voice in long calls.** In calls longer than about 40 minutes with Bluetooth headphones and the built-in microphone, parts of what you said could be missing. The microphone is now recorded for the whole call, and if some sound is still lost, the app tells you.
- **When a recording stops by itself.** Pichi Voice now shows a notification, for example when the microphone disappears. After a call has ended, the recording goes on while people are still talking. Words you dictated before the microphone disappeared are recognized instead of being lost.
- **What call detection reads.** To notice a call, Pichi Voice checks the address of the active tab and, on pages of supported call services, including Slack and Telegram in the browser, the names of buttons and headings. The address and these names are not sent anywhere. Detailed anonymous analytics, if you have it on, records only which call service was found and whether its mute was noticed. This works in Chrome, Safari, Edge, Arc, Brave, Helium and Yandex Browser. The switch is **Include browser meetings** under **Automation & storage**. If you turned it off before, it stays off.
- **Command Mode protects secrets.** With **Ask before risky commands** on, a command that reads a usual place for keys, passwords, tokens or shell history also asks first, even if it changes nothing.
- **Dictation during cloud summaries.** While a cloud provider writes a meeting summary, the speech model stays loaded on your Mac.
- **Faster and lighter.** Starting the app no longer rereads all saved audio, pages open faster, and the window needs less processor time while a meeting is recorded.
- **No cut-off answers.** If an AI provider stops an answer with an error, Pichi Voice no longer takes the cut-off text for the finished answer.
- **Two short questions.** After at least a week and five recordings, Pichi Voice may ask how likely you are to recommend it, at most once in 180 days. After a crash it may ask what you were doing. An answer is sent only when you press **Send** and does not depend on the analytics setting. **Not now** closes the question.

### Install

For Macs with Apple silicon and macOS 15 or later. Check for updates in Pichi Voice, or download [**Pichi-Voice.dmg**](https://github.com/Pichi-AI/pichi-voice/releases/download/v0.6.0/Pichi-Voice.dmg) and drag Pichi Voice to Applications.

The app is signed with Developer ID and notarized by Apple. Corresponding source, license notices and checksums are attached. Based on FluidVoice under GPL-3.0.

---

<a name="release-0-6-0-ru"></a>

## Русский

### Что нового

Ваш голос не пропадает в долгих звонках, после записи встречи больше не ждут загрузки модели речи, длинные расшифровки открываются по страницам, а звонки в браузере определяются без дополнительной настройки.

- **Меньше ожидания после записи.** Встречу можно переименовать во время обработки, а другие в списке ещё и удалить. Готовую расшифровку можно сразу править.
- **Расшифровка по страницам.** Длинная встреча открывается по страницам с кнопками «Назад» и «Далее», и окно не зависает. Копирование и экспорт по-прежнему берут весь текст.
- **Звонки в браузере.** Теперь Pichi Voice предлагает записать звонок в Google Meet, Zoom, Teams и других сервисах в браузере. Выключить это можно в настройках на странице встреч.
- **Ваш голос в долгих звонках.** В звонках дольше примерно 40 минут с Bluetooth-наушниками и встроенным микрофоном могла пропадать часть ваших слов. Теперь микрофон записывается весь звонок, а если звук всё же потерян, приложение скажет об этом.
- **Если запись прервалась сама.** Теперь придёт уведомление, например когда пропал микрофон. Если звонок закончился, а люди ещё говорят, запись продолжается. Сказанное в диктовке до пропажи микрофона распознаётся, а не теряется.
- **Что читает определение звонков.** Чтобы заметить звонок, приложение проверяет адрес активной вкладки, а на страницах поддерживаемых сервисов, в том числе Slack и Telegram в браузере, также названия кнопок и заголовков. Адрес и эти названия никуда не отправляются. Подробная анонимная аналитика, если она включена, сохраняет только то, какой сервис найден и было ли замечено отключение микрофона в нём. Это работает в Chrome, Safari, Edge, Arc, Brave, Helium и Яндекс Браузере. Переключатель **Учитывать встречи в браузере** находится в разделе **Автоматизация и хранение**. Если вы выключили его раньше, он останется выключенным.
- **Режим команд бережёт секреты.** Если включено **Спрашивать перед рискованными командами**, разрешение теперь нужно и команде, которая читает обычные места хранения ключей, паролей, токенов или историю терминала, даже когда она ничего не меняет.
- **Диктовка во время облачных итогов.** Пока итоги встречи готовит облачный сервис, модель речи остаётся загруженной на вашем Mac.
- **Быстрее и легче.** При запуске приложение больше не перечитывает весь сохранённый звук, страницы открываются быстрее, а окно меньше нагружает процессор, пока идёт запись.
- **Без обрывков вместо ответа.** Если ИИ-сервис прервал ответ ошибкой, Pichi Voice больше не принимает обрывок текста за готовый ответ.
- **Два коротких вопроса.** Не раньше чем через неделю и пять записей Pichi Voice может спросить, готовы ли вы его рекомендовать, не чаще раза в 180 дней. После сбоя приложение может спросить, что вы делали. Ответ уходит только по кнопке **Отправить** и не зависит от настройки аналитики. **Не сейчас** закрывает вопрос.

### Установка

Для Mac с чипом Apple и macOS 15 или новее. Проверьте обновления в Pichi Voice или скачайте [**Pichi-Voice.dmg**](https://github.com/Pichi-AI/pichi-voice/releases/download/v0.6.0/Pichi-Voice.dmg) и перетащите Pichi Voice в «Программы».

Приложение подписано Developer ID и нотаризовано Apple. К релизу приложены исходный код, уведомления о лицензиях и контрольные суммы. На основе FluidVoice под лицензией GPL-3.0.

---

**Changes / Изменения:** #246, #248, #256, #257, #267, #268, #269, #270

**Source / Исходный код:** [v0.6.0](https://github.com/Pichi-AI/pichi-voice/tree/v0.6.0)
