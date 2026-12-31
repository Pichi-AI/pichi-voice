# Pichi Voice for Chrome

[Privacy policy / Политика конфиденциальности](store/PRIVACY.md) · [Release procedure / Публикация](store/RELEASE.md) · [Support / Поддержка](https://pichi.ai/voice/support/)

## What you can do

Pichi Voice displays the microphone and call status that a supported meeting page exposes. Open the extension on a call in Google Meet, Yandex Telemost, Kontur Talk, Microsoft Teams or Zoom on the web. Participant counts, speaker counts and screen-sharing indicators appear only when the site provides usable evidence. The panel works without a Pichi account. Some layouts and languages are unsupported.

The optional Mac integration requires a Pichi Voice release with the Chrome connector. Older builds may lack it. The panel can show the meeting even when no Mac app is listening. In a compatible build, choose **Install in Chrome** in Pichi Meet settings, then approve the extension in the Chrome Web Store. Registration is for the current macOS user. A registered connector does not prove the extension was added in this Chrome profile.

Keep one call open. On Google Meet, Yandex Telemost or a supported Kontur Talk workspace, choose **Select this meeting** in the panel when the connector is available. This lets Pichi Voice associate microphone changes in that tab with the meeting on your Mac. After a reload, tab replacement or room change, select again. Start recording in Pichi Voice. Confirm the microphone indicator there. Kontur Talk requires extension 0.3.4 or later and a Mac app with Kontur microphone support. A workspace address and room name must both match. **Delivered** means the local connector received the status. It does not establish that a recording exists or that its audio follows the meeting. Use the app's own pause for private speech.

In 0.3.8, a change to a recognized local microphone button on a Teams or Zoom web toolbar triggers an immediate check, including in a background tab. These services still report basic status. Use Pichi Voice on the Mac to control the recording.

Starting with 0.3.6, opening the panel on another tab can show the meeting service and microphone status. This read-only view needs one recent call and confirmation that the Mac received its latest update. It shows no meeting link, title or participant details. To select a supported meeting, open its tab and click the Pichi Voice icon there.

If you briefly mute and unmute before selecting the meeting, the Mac may wait for the call window to confirm the change. Starting with 0.3.5 the extension can ask that same tab to check its microphone once more after about two seconds. The tab must still be in the same call. If the page is asleep or the signals disagree, the microphone can stay paused longer.

## Как пользоваться

Откройте расширение Pichi Voice на странице звонка. Поддерживаются веб-версии Google Meet, Яндекс Телемоста, Контур.Толка, Microsoft Teams и Zoom. Панель показывает состояние микрофона, а при наличии надёжных индикаторов также число участников, говорящих и состояние показа экрана. Панель работает без аккаунта Pichi. Некоторые языки, варианты интерфейса и встроенные клиенты могут не поддерживаться.

Для связи с Mac нужна версия Pichi Voice с локальным компонентом Chrome. В совместимой сборке откройте настройки Pichi Meet, нажмите **«Установить в Chrome»** и подтвердите установку в магазине. Подготовка компонента на Mac сама по себе не подтверждает установку расширения в конкретном профиле Chrome.

1. В Pichi Meet включите синхронизацию микрофона со звонком. Для предложений начать запись также включите обнаружение звонков и проверку вкладок. Выберите Google Chrome как источник звука.
2. Оставьте открытым один звонок. В Google Meet, Яндекс Телемосте или поддерживаемой комнате Контур.Толка откройте расширение и нажмите **«Выбрать эту встречу»**. Если панель не видит звонок, покажите элементы управления и повторите проверку. Если сигнал не удаётся подтвердить, сначала приостановите запись и только затем обновите страницу встречи. Обновление страницы может потребовать повторного входа в звонок.
3. Запустите запись в Pichi Voice. Проверяйте индикатор приложения. Для Толка нужны расширение 0.3.4 или новее и версия Mac с поддержкой микрофона Толка. При сверке комнаты учитываются и адрес организации, и регистр имени комнаты. **«Доставлено»** подтверждает доставку локальному компоненту. Изменение разметки, несколько звонков, смена документа, заморозка вкладки или сбой соединения могут привести к пропуску события. Для приватного разговора вручную приостановите запись микрофона в самом Pichi Voice. Автоматическое включение не снимает ручную паузу.
4. После смены комнаты или перезагрузки выберите встречу заново. Для записи видео вынесите вкладку в отдельное окно и выберите его в приложении. Звук Chrome может включать воспроизведение других вкладок. Расширение не захватывает экран, звук или видео.

С версии 0.3.6 на другой вкладке можно увидеть сервис и состояние микрофона. Панель показывает их, если идёт один звонок и Mac подтвердил получение последнего сигнала. Ссылка, название встречи и сведения об участниках здесь скрыты. Чтобы выбрать встречу, откройте вкладку звонка и нажмите там значок Pichi Voice.

Если вы ненадолго выключили и снова включили микрофон до выбора встречи, приложение может ждать подтверждения от окна звонка. Начиная с версии 0.3.5 расширение может через две секунды ещё раз проверить микрофон в той же вкладке и комнате. Если браузер приостановил вкладку или сигналы расходятся, пауза может продлиться дольше.

## Протокол

Страница определяется только по точным маскам HTTPS из manifest.json и разрешённым маршрутам из routing.js. На страницах клиентов с одним адресом для нескольких состояний требуются собственные кнопки выхода и микрофона на одной панели. Для Телемоста поддерживаются открытый Shadow DOM и проверенная вложенная страница той же комнаты на том же сайте. Внешний виджет сам по себе не подтверждает звонок. События не поступают из режима инкогнито.

Обычные изменения объединяются за 90 мс. После изменения или замены распознанной кнопки микрофона на панели звонка расширение сразу перепроверяет её состояние. С версии 0.3.8 это относится и к веб-версиям Teams и Zoom в фоновой вкладке. В них по-прежнему доступен только базовый статус. Управляйте записью в Pichi Voice на Mac. В режиме активного звонка подтверждение идёт раз в четыре секунды. При проблемах с передачей выключения возможны две ограниченные повторные попытки с исходным временем. Позднее включение не воспроизводится. Браузер может задерживать фоновую вкладку.

В режиме v1 приложение получает сервис, состояние звонка, микрофона и показа экрана, доступные числа участников и говорящих, случайный идентификатор сеанса и счётчик. Для v2 в Meet, Телемосте и поддерживаемых комнатах Толка передаются также время наблюдения, выбор вкладки и отпечаток комнаты с одноразовым идентификатором. При переходе без перезагрузки процесс расширения проверяет текущую комнату в точном документе. Ссылка и номер комнаты в [Native Messaging](https://developer.chrome.com/docs/extensions/develop/concepts/native-messaging) не передаются.

## Для разработчика

Проверки из корня репозитория запускаются на синтетических данных. Тесты host требуют macOS и инструментов Swift.

```sh
node --test Tests/Standalone/meeting-browser/*.test.cjs
python3 -B -S Tests/Standalone/meeting-browser/package_test.py
python3 -B -S Tests/Standalone/meeting-browser/host_test.py
```

Разработка распакованной версии предназначена для отдельной тестовой установки. Используйте постоянный каталог с файлами из собранного ZIP. На странице `chrome://extensions` выберите режим разработчика и загрузку распакованного расширения. Локальный ID отличается от магазинного. На тестовом Mac с Xcode при отсутствии другой регистрации выполните `python3 tools/meeting-browser/install.py install EXTENSION_ID` со своим локальным ID. Для удаления сначала закройте Pichi Voice после завершения записи, отключите расширение и выполните `python3 tools/meeting-browser/install.py uninstall EXTENSION_ID`. Установщик проверяет точный ID и контрольные суммы. Не заменяйте чужую регистрацию.

Изменение файлов распакованного расширения требует его перезагрузки через Chrome и обновления старых тестовых вкладок. Для установки из магазина обновления выпускаются под тем же ID. Chrome сам применяет одобренные обновления.
