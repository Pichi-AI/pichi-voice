# Direct meeting calendars on macOS

The home page, call prompt and live recorder can use selected direct calendars without enabling Apple Calendar. Apple remains a separate opt-in. When a direct invitation is eligible, automatic linking requires a verified room. The user can pick a meeting manually when a room cannot be verified. The recording keeps the meeting title, time and canonical room without the invitation body, login parameters or remote guest list. An invitation does not identify a speaker.

The live lookup runs alongside recording and is cancelled when capture stops. Cancelled reads and deselected calendars cannot supply a new link. Finishing or reprocessing a recording never requests a new remote calendar range. With direct sources selected, the recorder keeps the live result to avoid relinking stale Apple copies. Apple-only setups keep the existing final lookup. A direct link chosen while recording stays with that recording after disconnect.

The starting point was FluidVoice `095024f96ce58501488c25822e9a8132c02e32ac`. Its synchronous `MeetingCalendarProviding` reads EventKit. Remote authorization and paged requests require async work. `MeetingCalendarConnection` runs those reads alongside the Apple provider, then uses the same invitation filter, event type and matcher. The next card and call prompt receive titles and times. No remote attendee roster is imported.

## Configure a signed build

Only use approved public native app registrations for the actual bundle identifier. Debug normally has the additional `.debug` suffix. Supply these build settings to the app target through the build configuration. They expand into [Info.plist](../../Info.plist). Do not put secrets, access tokens, development accounts or a web client secret in the build.

| Provider | Build settings | Callback and permissions |
| --- | --- | --- |
| Google | `PICHI_CALENDAR_GOOGLE_ID` and `PICHI_CALENDAR_GOOGLE_SCHEME` | Enable Calendar API in an approved project. Use the [iOS client type for macOS](https://developers.google.com/identity/sign-in/ios/start-integrating), the registered bundle ID and the reversed client ID as the scheme. The return URL is `<reversed-client-id>:/oauth2redirect`. Request [calendar.calendarlist.readonly and calendar.events.readonly](https://developers.google.com/workspace/calendar/api/auth). Check consent, test users and verification status before distribution. |
| Outlook and Microsoft 365 | `PICHI_CALENDAR_OUTLOOK_ID` | Use an Entra [macOS public client](https://learn.microsoft.com/en-us/entra/identity-platform/scenario-desktop-app-configuration) with `msauth.<bundle-id>://auth` and the appropriate account types for the common endpoint. Delegated `Calendars.Read` covers non-Teams links in bodies. `offline_access` allows refresh. No directory, mail or application permission is requested. Shared mailboxes requiring additional permissions are outside this configuration. |
| Yandex | `PICHI_CALENDAR_YANDEX_ID` | Require an approved redirect of `<bundle-id>://calendar-yandex` and the [authorization code flow with PKCE](https://yandex.ru/dev/id/doc/ru/codes/code-url). Verify acceptance of this exact callback in the intended registration before setting the ID. The [Calendar API](https://yandex.ru/dev/yandex-360/calendar/ru/access) needs `calendar:calendars.read` and `calendar:events.read`. On expiry, disconnect and sign in again. Yandex [refresh](https://yandex.ru/dev/id/doc/ru/tokens/refresh-client) requires a client secret. |

For example, a synthetic Google ID of `123-example.apps.googleusercontent.com` pairs with `com.googleusercontent.apps.123-example`. Never ship example identifiers. Missing IDs and mismatched Google schemes leave sign-in unavailable. Presence of a correctly formatted ID does not verify registration, tenant policy, consent or token exchange.

### Preserve approved connections across Mac updates

A new checkout has no private build inputs. For a calendar-enabled Pichi Voice installation, keep the approved public IDs in a separate file outside Git. Use one `SETTING = value` line for each enabled provider from the table above. The Google return scheme is derived from its ID. A supplied scheme must agree. Keep testing and production registrations separate. Never include secrets, accounts or arbitrary Xcode directives.

Prepare the input in the checkout that will build the app. When analytics is enabled, prepare its [own configuration](analytics.md) first and add `--with-analytics` to the first command. The generated file then includes the local analytics file by name.

```sh
python3 -B -S scripts/dev/calendar-config.py --registrations "$calendar_registrations" --prepare
# Pass -xcconfig "$PWD/.build/private/pichi-native-calendars.xcconfig" to xcodebuild.
python3 -B -S scripts/dev/calendar-config.py --registrations "$calendar_registrations" --verify "$signed_app"
```

Check the exact signed bundle before replacing the installed copy, then check the installed bundle again. A mismatch means the selected account integration or its return scheme will change. Rebuild with the intended inputs. Do not edit a signed plist. The check does not sign in or read events. Builds intentionally delivered without direct calendars keep the Apple-only option.

## Behavior and acceptance

1. Start with no client settings. Confirm that the direct rows explain their state and offer no login action. Only choosing Apple may request EventKit permission.
2. With approved sign-in and synthetic test calendars, deny Apple access. Choose a direct provider. Cancel once, then sign in. Confirm that all calendars initially stay off. Select two calendars and check the next card, then disable one. A newly discovered calendar must stay off.
3. Compare a recurring room and a moved exception in [Google expanded events](https://developers.google.com/workspace/calendar/api/v3/reference/events/list), [Graph calendarView](https://learn.microsoft.com/en-us/graph/api/calendar-list-calendarview?view=graph-rest-1.0) and [Yandex occurrences](https://yandex.ru/dev/yandex-360/calendar/ru/api/events/get-events). Check a provider-specific video field, a link in the description, an all-day event, a declined invite, a cancellation and a link to a service homepage. Only concrete rooms belong in results.
4. Enable Apple separately. Matching room sets and times collapse across accounts. An exception with a shared iCalendar UID and original start supersedes the older copy. A provider that omits a deleted or moved occurrence entirely cannot invalidate an independently stale copy with no matching evidence. Calendar ranking chooses between copies. A failed provider is marked unavailable and other responses remain usable.
5. Disconnect while a read is in flight. The slot is disabled before deleting the local Keychain item. If deletion fails, retry disconnecting. Switching app profiles must hide calendar names and late results. Revocation is separate. Use **Manage access** for [Google](https://myaccount.google.com/connections), [Microsoft work or school](https://myapplications.microsoft.com/) and [Yandex](https://id.yandex.ru/personal/data-access), or the [personal Microsoft account](https://account.live.com/consent/Manage) link. Removing consent at a provider can affect other devices.
6. Run the focused tests in the combined macOS app under the normal [test procedure](testing.md).

```sh
bash scripts/dev/macos.sh regression \
  -only-testing:FluidDictationIntegrationTests/DirectCalendarTests \
  -only-testing:FluidDictationIntegrationTests/MeetingSessionCoordinatorTests \
  -only-testing:FluidDictationIntegrationTests/MeetingCalendarAdmissionTests \
  -only-testing:FluidDictationIntegrationTests/PichiMeetingCalendarUITests
```

The automated cases substitute a system browser, HTTP responses, Apple source and in-memory credentials. They cannot establish native consent, successful live login, real Keychain access, actual synchronization delays or remote revocation.
