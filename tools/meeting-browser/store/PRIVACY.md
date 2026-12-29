# Pichi Voice for Chrome
## Privacy policy

Effective December 28, 2026. This notice covers the Pichi Voice Chrome extension distributed by Aspirity, ID `meljhadhpchgnbnclhchopgnilnimncc`. [Русская версия](#политика-конфиденциальности).

### What the extension does

The extension shows the status of a browser meeting. On a Mac with the optional Pichi Voice connector, it also sends local meeting signals to the app so it can follow changes such as mute and unmute. A signal does not start recording. Verify the recording indicator in the app and use the app's own microphone pause when you need privacy.

### Data handled in Chrome

- **Page addresses.** Chrome runs the extension on Google Meet, Yandex Telemost, Kontur Talk, Microsoft Teams and Zoom web clients. It checks the current address locally to recognize a room and distinguish it from settings or a lobby. It can check a matching embedded Telemost room on the same site. It does not query your browsing history or monitor unrelated sites.
- **Page content and activity.** On supported meeting pages, it reads the labels, state and structure of call controls and available indicators of the participant count, active speakers and screen sharing. It follows changes while the meeting tab is in the background. It does not collect chat messages, participant names, account details, passwords, keystrokes, media or screenshots. It cannot turn on the microphone or camera.
- **Technical identifiers.** Chrome tab and document identifiers keep observations tied to one page. The extension uses temporary random session IDs, sequence numbers, timestamps and a session-specific fingerprint of the room. It does not build browsing profiles or keep a persistent meeting history.

### Where the data goes

The extension runs locally. When a supported call is recognized it can send the service name, call phase, microphone and screen-sharing status, available counts, timing, temporary session data, room fingerprint and whether the user selected the meeting through Chrome Native Messaging to the local Pichi Voice connector. It does not send page addresses, room links, names, page text, audio or video over that connection. The extension itself has no analytics service and does not upload these signals to a server. The panel can show meeting status even without the Mac app.

The separate Mac app can use these signals to suggest a recording and to handle mute changes. Its recording, storage, processing, sharing and diagnostic settings apply independently. In builds with analytics, detailed usage reports to PostHog can include the meeting service, browser or app, recording outcome and whether mute was observed. Detailed analytics can be on by default. You can turn it off in Settings > Dictation > Privacy. See the [Mac app privacy guide](../../../docs/product/privacy.md). If you open support links, the destination site's own privacy terms apply.

### Retention and controls

The extension holds observations in memory. A meeting signal expires after ten seconds without renewal. Inactive connection state is released when the background worker goes idle. No extension database, synced history or cookies are created. You can restrict site access, disable or remove the extension in Chrome. Reload open meeting tabs after a change. Manage any recordings separately in Pichi Voice. Removing the extension leaves the Mac app and its existing files in place.

### Limited Use and support

Pichi Voice's use and transfer of information received from Chrome APIs complies with the [Chrome Web Store User Data Policy](https://developer.chrome.com/docs/webstore/program-policies/policies#limited-use), including its Limited Use requirements. Information is used only to provide or improve the meeting status feature. We do not sell user data, transfer it for unrelated purposes, use it for advertising or use it to assess creditworthiness or for lending.

For questions or privacy requests, contact [Pichi Voice support](https://pichi.ai/voice/support/) or email [hello@pichi.ai](mailto:hello@pichi.ai). Please do not send meeting links or recordings in a support request.

## Политика конфиденциальности

Действует с 28 декабря 2026 года. Эта политика относится к расширению Pichi Voice для Chrome, издатель Aspirity, идентификатор `meljhadhpchgnbnclhchopgnilnimncc`.

### Назначение

Расширение показывает состояние встречи в браузере. Если на Mac настроен локальный компонент Pichi Voice, расширение также передаёт приложению изменения, в том числе включение и выключение микрофона во встрече. Такой сигнал не запускает запись. Проверяйте индикатор записи в приложении. Для приватного разговора приостановите запись микрофона в самом приложении.

### Обработка данных в Chrome

- **Адреса страниц.** Расширение работает в веб-версиях Google Meet, Яндекс Телемоста, Контур.Толка, Microsoft Teams и Zoom. Оно локально проверяет адрес текущей страницы, чтобы отличить комнату от настроек или экрана входа. Для Телемоста проверяет также вложенную страницу той же комнаты на том же сайте. Расширение не запрашивает историю посещений и не отслеживает посторонние сайты.
- **Содержимое страницы и активность.** На поддерживаемых страницах встреч расширение проверяет подписи, состояние и расположение кнопок звонка, доступные индикаторы числа участников, говорящих и показа экрана. Оно отслеживает изменения и в фоновой вкладке. Расширение не собирает переписку, имена участников, данные аккаунта, пароли, нажатия клавиш, медиаданные и снимки экрана. Оно не может включить камеру или микрофон.
- **Технические идентификаторы.** Для привязки к одной странице нужны идентификаторы вкладки и документа. Расширение использует временный случайный идентификатор сеанса, порядковые номера, время наблюдения и отпечаток комнаты, который меняется с каждым сеансом. Оно не составляет профиль посещений и не сохраняет историю встреч.

### Передача данных

Расширение работает локально. Когда оно распознаёт звонок, через Chrome Native Messaging в локальный компонент Pichi Voice могут поступать название сервиса, состояние звонка, микрофона и показа экрана, доступные счётчики, отметки времени, временные данные сеанса, отпечаток комнаты и признак ручного выбора встречи. Адрес страницы, ссылка на встречу, имена, текст страницы, звук и видео не передаются по этому каналу. У расширения нет собственной аналитики. Оно не отправляет эти сигналы на сервер. Панель может показывать состояние звонка без приложения для Mac.

Приложение для Mac может использовать сигналы, чтобы предложить запись и учитывать состояние микрофона. Для записи, хранения, обработки, обмена и диагностики у него отдельные настройки. В сборках с аналитикой подробные отчёты в PostHog могут включать сервис встречи, тип клиента, результат записи и факт обнаружения выключенного микрофона. Подробная аналитика может быть включена по умолчанию. Её можно выключить в настройках конфиденциальности диктовки. Подробнее в [руководстве приложения для Mac](../../../docs/product/privacy.md). При переходе по ссылкам поддержки действует политика соответствующего сайта.

### Хранение и управление

Расширение держит наблюдения в оперативной памяти. Статус встречи истекает через десять секунд без обновления. Временные данные неактивного соединения освобождаются при переходе фонового процесса в режим ожидания. Расширение не создаёт собственной базы данных, синхронизируемой истории или файлов cookie. Можно ограничить доступ к сайтам в настройках Chrome, отключить или удалить расширение. После изменения перезагрузите открытые вкладки встреч. Записями можно управлять в Pichi Voice. При удалении расширения приложение для Mac и его файлы остаются на устройстве.

### Ограничения использования и поддержка

Использование и передача сведений, полученных через API Chrome, соответствуют [правилам Chrome Web Store о данных пользователей](https://developer.chrome.com/docs/webstore/program-policies/policies#limited-use), включая требования Limited Use. Сведения служат только для работы и улучшения функции определения состояния встречи. Мы не продаём данные пользователей, не передаём их для посторонних целей и не используем их для рекламы, оценки кредитоспособности или кредитования.

Вопросы и запросы можно направить через [поддержку Pichi Voice](https://pichi.ai/voice/support/) или по адресу [hello@pichi.ai](mailto:hello@pichi.ai). Не присылайте ссылки на встречи и записи в обращении.
