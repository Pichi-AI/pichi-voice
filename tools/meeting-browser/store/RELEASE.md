# Pichi Voice release procedure for Chrome

The [Chrome Web Store listing](https://chromewebstore.google.com/detail/pichi-voice/meljhadhpchgnbnclhchopgnilnimncc) uses item ID `meljhadhpchgnbnclhchopgnilnimncc`. Public access starts after Google approval and publication. A dashboard draft is not a release.

## Prepare an update

1. Review the changes to meeting data and site access. Keep the [privacy policy](PRIVACY.md), panel text, disclosures and review instructions consistent. Check that no new permission is requested without a feature that needs it. Maintain both languages.
2. Use a higher numeric Chrome version with up to four components. Run the [browser and connector tests](../README.md#для-разработчика). Build from a clean revision into a new file outside the repository. Use the actual previous uploaded version for an update. This example packages 0.3.3 after the 0.3.1 submission.

```sh
python3 -B -S tools/meeting-browser/package.py --previous-version 0.3.1 --output "$HOME/Downloads/Pichi-Voice-0.3.3.zip"
```

3. Verify the printed digest, exact file list and root manifest. The archive contains the extension runtime, icons, locales, distribution notice and a verbatim copy of the [project license](../../../LICENSE). Keep the native host, helper installer, tests, editable artwork, credentials and private evidence out of the upload.
4. Check the real panel, localization, privacy and dark mode. Test join, mute, unmute, tab switches, simultaneous meetings, pause in the Mac app, reconnection, loss of the host and room changes. For audio claims compare the saved tracks with a controlled call. A unit test alone cannot establish behavior in Chrome.
5. In the [Developer Dashboard](https://chrome.google.com/webstore/devconsole) open the existing item and upload the new package. Do not create a new item for an update. Keep the ID and native host origin fixed. Check the version processed by Google. Review both localized listings, [artwork](artwork/README.md), privacy, distribution and test instructions. Keep screenshots free of real participant data.
6. Submit only the reviewed package. Track review, publication, listing visibility and installed version as separate states. After approval verify a new install and update in Chrome. Confirm that the signed local component is accessible to that installation and that microphone changes are reflected in the saved test recording.

Chrome distributes the signed update and applies it when the extension is idle. No external update URL, remote code or background reload is required. If a release needs correction, ship the reviewed correction as a higher version through the same item. Keep the last known good source and artifacts.

## Публикация

Для обновлений используйте существующую карточку Pichi Voice и тот же ID. После повышения версии проверьте обе локали, состав архива, разрешения и совместимость с подписанным компонентом на Mac. Сборка, отправка, одобрение Google и установка в Chrome подтверждаются отдельно. В случае ошибки подготовьте исправление с более высоким номером версии и отправьте его через ту же карточку. Не перезагружайте расширение во время записи.

[Google publishing guide](https://developer.chrome.com/docs/webstore/publish) · [Version rules](https://developer.chrome.com/docs/extensions/reference/manifest/version) · [Update lifecycle](https://developer.chrome.com/docs/extensions/develop/concepts/extensions-update-lifecycle) · [Chrome Web Store assets](https://developer.chrome.com/docs/webstore/images)
