[English](#release-0-5-0-en) · [Русский](#release-0-5-0-ru)

<a name="release-0-5-0-en"></a>

## English

### What's new

- In supported calls, Pichi Voice can pause recording your microphone when you mute in the call. Computer audio keeps recording. Unmuting in the call resumes recording your voice if the microphone is also on in Pichi Voice. You can set this in **Automation & storage** before your next recording.
- This version sends a one-time installation signal to Pichi's EU PostHog project when you first open it, including after updating an existing copy. The signal includes a random installation ID, the app version and whether you are in guest mode. Signing in or out updates the guest flag under the same ID. Detailed usage analytics remains optional. [Privacy and data handling](https://github.com/Pichi-AI/pichi-voice/blob/f8e573aa8aff009e8430bbd3d3318724b64fb25b/docs/product/privacy.md#usage-analytics-on-mac)

### Install

For Macs with Apple silicon and macOS 15 or later. Download [**Pichi-Voice.dmg**](https://github.com/Pichi-AI/pichi-voice/releases/download/v0.5.0/Pichi-Voice.dmg), open it and drag Pichi Voice to Applications. If you already use Pichi Voice, check for updates in the app.

The app is signed with Developer ID. Apple notarized the app and the disk image. Corresponding source, license notices and checksums are attached. Based on FluidVoice under GPL-3.0.

---

<a name="release-0-5-0-ru"></a>

## Русский

### Что нового

- Если вы выключите микрофон в поддерживаемом звонке, Pichi Voice может приостановить запись вашего голоса. Звук компьютера продолжит записываться. Когда вы включите микрофон в звонке, запись голоса возобновится, если он включён и в самом Pichi Voice. Настройку можно изменить в разделе «Автоматизация и хранение» перед следующей записью.
- При первом запуске этой версии приложение отправляет разовый сигнал установки в проект Pichi в PostHog в ЕС. Это касается и первого запуска после обновления. Сигнал содержит случайный ID установки, версию приложения и признак гостевого режима. При входе и выходе признак обновляется с тем же ID. Подробная статистика собирается по желанию. [Конфиденциальность и обработка данных](https://github.com/Pichi-AI/pichi-voice/blob/f8e573aa8aff009e8430bbd3d3318724b64fb25b/docs/product/privacy.md#usage-analytics-on-mac)

### Установка

Для Mac с чипом Apple и macOS 15 или новее. Скачайте [**Pichi-Voice.dmg**](https://github.com/Pichi-AI/pichi-voice/releases/download/v0.5.0/Pichi-Voice.dmg), откройте его и перетащите Pichi Voice в «Программы». Если приложение уже установлено, проверьте обновления в Pichi Voice.

Приложение подписано Developer ID. Apple нотаризовала приложение и образ DMG. К релизу приложены исходный код, уведомления о лицензиях и контрольные суммы. На основе FluidVoice под лицензией GPL-3.0.

---

**Changes / Изменения** #217, #223

**Source / Исходный код** `f8e573aa8aff009e8430bbd3d3318724b64fb25b`
