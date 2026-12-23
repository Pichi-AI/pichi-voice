[English](#release-0-5-2-en) · [Русский](#release-0-5-2-ru)

<a name="release-0-5-2-en"></a>

## English

### What's new

Recovery of a meeting's transcript, calls in the browser and feedback by email.

- **Meeting recovery.** If live transcription breaks while a meeting is running, Pichi Voice now transcribes the saved audio once after you stop. If that also fails, the text captured so far stays available.
- **Browser meetings on by default.** On a new installation, meetings in browser tabs are detected from the first launch. Pichi Voice checks the address of the active tab, and on meeting pages it also reads button and heading names to see whether you are in a call. None of this is sent anywhere. Existing installations keep their current choice. You can change it in **Include browser meetings**.
- **Recording kept when the text is incomplete.** If part of a transcript is missing, the meeting audio is now kept even if you chose to delete it after transcription, so it can be processed again.
- **Feedback by email.** In the feedback form, **Open email draft** opens a message to hello@pichi.ai in your mail app. You review and send it yourself.
- Some bugs were fixed.

### Install

For Macs with Apple silicon and macOS 15 or later. Check for updates in Pichi Voice, or download [**Pichi-Voice.dmg**](https://github.com/Pichi-AI/pichi-voice/releases/download/v0.5.2/Pichi-Voice.dmg) and drag Pichi Voice to Applications.

The app is signed with Developer ID and notarized by Apple. Corresponding source, license notices and checksums are attached. Based on FluidVoice under GPL-3.0.

---

<a name="release-0-5-2-ru"></a>

## Русский

### Что нового

Восстановление расшифровки встречи, звонки в браузере и отзывы по почте.

- **Восстановление встречи.** Если живая расшифровка прервалась во время встречи, после остановки Pichi Voice один раз расшифрует сохранённое аудио. Если и это не получится, уже готовый текст останется доступным.
- **Встречи в браузере включены по умолчанию.** На новой установке встречи во вкладках браузера определяются с первого запуска. Приложение проверяет адрес активной вкладки, а на страницах встреч также читает названия кнопок и заголовков, чтобы понять, идёт ли звонок. Эти данные никуда не отправляются. На уже установленных копиях ваш выбор не меняется. Его можно изменить в настройке **Учитывать встречи в браузере**.
- **Запись сохраняется, если текст неполный.** Если в расшифровке чего-то не хватает, аудио встречи теперь сохраняется, даже если выбрано удаление после расшифровки. Тогда его можно обработать ещё раз.
- **Отзыв по почте.** В форме обратной связи кнопка **Открыть черновик письма** открывает письмо на hello@pichi.ai в вашей почтовой программе. Вы проверяете и отправляете его сами.
- Исправлены некоторые ошибки.

### Установка

Для Mac с чипом Apple и macOS 15 или новее. Проверьте обновления в Pichi Voice или скачайте [**Pichi-Voice.dmg**](https://github.com/Pichi-AI/pichi-voice/releases/download/v0.5.2/Pichi-Voice.dmg) и перетащите Pichi Voice в «Программы».

Приложение подписано Developer ID и нотаризовано Apple. К релизу приложены исходный код, уведомления о лицензиях и контрольные суммы. На основе FluidVoice под лицензией GPL-3.0.

---

**Changes / Изменения:** #226, #228, #229, #230, #235, #237, #238, #240

**Source / Исходный код:** [v0.5.2](https://github.com/Pichi-AI/pichi-voice/tree/v0.5.2)
