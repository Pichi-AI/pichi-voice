[English](#release-0-5-2-en) · [Русский](#release-0-5-2-ru)

<a name="release-0-5-2-en"></a>

## English

### What's new

Safer meeting recording and a few smaller fixes.

- **Meeting recovery.** If live transcription breaks while a meeting is running, Pichi Voice now transcribes the saved audio once after you stop. If that also fails, the text captured so far stays available.
- **Google Meet mute.** Pichi Voice follows the microphone button in Google Meet more reliably, including when the page redraws the button.
- **Browser meetings on by default.** On a new installation, meetings in browser tabs are detected from the first launch. The app reads only the address of the active tab, and does not store or send it. Existing installations keep their current choice. You can change it in **Include browser meetings**.
- **Feedback by email.** In the feedback form, **Open email draft** opens a message to hello@pichi.ai in your mail app. You review and send it yourself.
- **Less disk space used.** Pichi Voice removes leftover temporary speech model files from earlier launches, about 0.8 GB for each launch.
- **Memory fixes.** Four cases where the app kept objects in memory after they were no longer needed are fixed.

### Install

For Macs with Apple silicon and macOS 15 or later. Check for updates in Pichi Voice, or download [**Pichi-Voice.dmg**](https://github.com/Pichi-AI/pichi-voice/releases/download/v0.5.2/Pichi-Voice.dmg) and drag Pichi Voice to Applications.

The app is signed with Developer ID and notarized by Apple. Corresponding source, license notices and checksums are attached. Based on FluidVoice under GPL-3.0.

---

<a name="release-0-5-2-ru"></a>

## Русский

### Что нового

Более надёжная запись встреч и несколько небольших исправлений.

- **Восстановление встречи.** Если живая расшифровка прервалась во время встречи, после остановки Pichi Voice один раз расшифрует сохранённое аудио. Если и это не получится, уже готовый текст останется доступным.
- **Микрофон в Google Meet.** Pichi Voice надёжнее следит за кнопкой микрофона в Google Meet, в том числе когда страница перерисовывает эту кнопку.
- **Встречи в браузере включены по умолчанию.** На новой установке встречи во вкладках браузера определяются с первого запуска. Приложение читает только адрес активной вкладки и не сохраняет и не отправляет его. На уже установленных копиях ваш выбор не меняется. Его можно изменить в настройке **Учитывать встречи в браузере**.
- **Отзыв по почте.** В форме обратной связи кнопка **Открыть черновик письма** открывает письмо на hello@pichi.ai в вашей почтовой программе. Вы проверяете и отправляете его сами.
- **Меньше занятого места на диске.** Pichi Voice удаляет временные файлы речевой модели, оставшиеся от прежних запусков. Каждый запуск оставлял около 0,8 ГБ.
- **Исправления памяти.** Исправлены четыре случая, когда приложение держало в памяти объекты, которые уже не нужны.

### Установка

Для Mac с чипом Apple и macOS 15 или новее. Проверьте обновления в Pichi Voice или скачайте [**Pichi-Voice.dmg**](https://github.com/Pichi-AI/pichi-voice/releases/download/v0.5.2/Pichi-Voice.dmg) и перетащите Pichi Voice в «Программы».

Приложение подписано Developer ID и нотаризовано Apple. К релизу приложены исходный код, уведомления о лицензиях и контрольные суммы. На основе FluidVoice под лицензией GPL-3.0.

---

**Changes / Изменения:** #226, #228, #229, #230, #235, #237, #238, #240

**Source / Исходный код:** [v0.5.2](https://github.com/Pichi-AI/pichi-voice/tree/v0.5.2)
