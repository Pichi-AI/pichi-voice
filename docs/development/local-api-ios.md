# Pichi Local API on iPhone and iPad

Status: first version, API 1. Code: `Sources/Mobile/MobileLocalAPI*.swift`, tests in `Tests/MobileIntegrationTests/MobileLocalAPITests.swift`.

Another app on the same iPhone or iPad can start and stop a Pichi Voice recording and read its live transcript. The other app owns everything it does with the text, for example suggesting a slide when it hears a keyword. Pichi only records and publishes.

The API is the same for every caller and takes only what a Pichi recording has: a title, a place and an external id. It has no fields for the caller's customers, visits or users, and Pichi does not interpret what it is given.

The interactive guide for integrators, in Russian, with samples, a sandbox and a PDF, is [`docs/local-api/`](../local-api/README.md). No data leaves the device: links go through iOS, and HTTP runs only on `127.0.0.1`.

There are two parts:

1. **Links** with the `pichivoice://` scheme start and stop a recording. They bring Pichi to the front, which iOS requires before an app may start the microphone, and Pichi answers by opening the caller's own return URL.
2. **HTTP on 127.0.0.1** delivers the current transcript while Pichi records in the background. It can neither start nor stop a recording. All a client can send there are two signs: that it is still running, for the optional [keep-alive](#keep-alive), and that it has [the whole text](#post-v1sessionsidreceivedafterseq).

There is no separate connection step. The first start asks the user once, and its answer carries the access `token` for later links. Every start answer carries a `session_token`: the key that opens this one recording over HTTP.

```mermaid
sequenceDiagram
    participant C as Client app
    participant P as Pichi Voice
    C->>P: pichivoice://v1/session/start (title, location, external_id, return_url)
    P->>P: first time only: the user allows, then recording starts
    P-->>C: return_url?status=recording&session_id=...&port=...&session_token=...&token=... (token only when new)
    C->>P: GET http://127.0.0.1:port/v1/sessions/{id}/events (Bearer session_token)
    P-->>C: state, partial, utterance ... (Server-Sent Events)
    C->>P: pichivoice://v1/session/stop (token, session_id, return_url)
    P-->>C: return_url?status=stopping (or stopped)&session_id=...&port=...&session_token=...
    P-->>C: the last words: partial, utterance ... then stopped (complete: true)
    C->>P: POST http://127.0.0.1:port/v1/sessions/{id}/received (the key ends)
```

## Links

Every link carries `return_url`, the caller's own URL that Pichi opens with its answer. Pichi adds its fields to the query of that URL and keeps the caller's own query items, so a client can add its own state, for example `myapp://pichi/callback?step=start`. Any app can open the caller's scheme with a made-up answer, for example with its own `port` to be sent the requests, so put a one-time value into `return_url` and accept only an answer that carries it. Pichi refuses return URLs with web, browser or system schemes (`http`, `https`, `x-safari-https`, `googlechrome`, `file`, `javascript`, `tel`, `mailto`, `shortcuts`, `pichivoice` and others): a token must never open in a browser. A link without a usable `return_url` is ignored, because there is nobody to answer. The scheme of `return_url` is also what the access belongs to: it is up to 100 characters long and compared without case.

Parameters are URL query items. Percent-encode `return_url` and every value. Unknown parameters are ignored.

### `pichivoice://v1/session/start`

| Parameter | Required | Meaning |
|---|---|---|
| `return_url` | yes | The caller's own URL. |
| `token` | from the second start on | The token from the first answer. |
| `title` | no | The recording's name in Pichi. Without it Pichi uses its default in-room title. |
| `location` | no | Where the recording is made, as text. It always wins over the device's own location, see [the recording's place](#the-recordings-place). |
| `external_id` | no | The caller's own reference. Pichi stores it with the recording without interpreting it and returns it over HTTP to the same app only. |
| `keepalive_s` | no | Turns [keep-alive](#keep-alive) on: after this many seconds without a sign from the caller Pichi ends the recording by itself. A whole number from 10 to 3600. Without it the recording waits for a stop. |

`title`, `location` and `external_id` take up to 200 characters each, without control characters. Spaces around `title` and `location` are dropped. A blank value counts as not sent, an empty `keepalive_s` too.

With a valid token Pichi starts at once and shows no question. Without a token, or with one that is damaged, unknown, removed by the user or issued to another return scheme, Pichi asks «Разрешить приложению «myapp» записывать и читать расшифровку?». The question names the scheme of `return_url`, because that is all iOS lets Pichi know about the caller, and offers «Разрешить и начать запись» or «Не разрешать».

Pichi then starts an in-room recording the same way as its own Record button (same model preparation, profile and privacy checks) and answers:

- `status=recording&session_id=<uuid>&port=<port>&session_token=<key>`, plus `keepalive_s=<seconds>` when keep-alive is on and `token=<token>` only when the user has just allowed the app. Keep the token in the Keychain. It replaces an earlier token of the same return scheme. `port` and `session_token` are missing when all eight ports are taken: the recording runs, but nobody can read it, and keep-alive stays off because no sign could arrive.
- `status=denied` when the user did not allow it.
- `status=error&reason=<reason>`. It also carries `token` when the user has just allowed the app but the recording could not start, so the next try does not ask again.

Repeating the start with the same token and the same `external_id` while that recording runs returns the same `session_id` and `session_token`, so a client can retry safely and finds its recording again after a relaunch. For [keep-alive](#keep-alive) it is a sign too. Without an `external_id` a second start is `busy`. While anything else is being recorded, the answer is `busy`, without a question. A start right after a stop is not `busy`: Pichi first finishes the last recording's live text (at most about 5 seconds) and then records, and the full text of the last recording is finished after the new one. `busy` comes when that takes longer. Only when «Сохранять аудиозаписи» is off, and the text is made from memory, is a start `busy` until that text is finished.

#### The recording's place

| The start link | «Использовать геолокацию для адресов записей» in Pichi | Saved with the recording |
|---|---|---|
| has `location` | on or off | that text; Core Location is not asked |
| has none, or a blank one | off | nothing; Core Location is not asked |
| has none, or a blank one | on | the device's own place at the start, if Pichi gets one (below) |

The place comes from the link that began the recording; repeating the start does not change it.

Pichi's own lookup never holds the start or the answer back. Pichi leaves the screen about a second after the link, and iOS serves an app without the `location` background mode for about ten seconds more (seen in the iOS 27.2 Simulator), so from then on Pichi takes the first fix of a continuous lookup that is at most 100 m wide. The place stays empty when:

- Pichi has no location access. A start link never shows the system question. The user grants access once in Pichi's Settings.
- «Precise Location» is off for Pichi: iOS then gives kilometres.
- no fix is good enough in time, for example on an iPad without GPS and without internet, or with a cold GPS indoors.
- the recording is stopped before the place is ready.

Without internet the position is saved without an address, and Pichi shows no place until it has one. The position is saved as soon as it is accepted, so a stop while the address is still awaited keeps it. It looks the address up later, while it is running and there is a network: when it notices the network again or a recording ends, one request at a time and at most 20 each time, stopping at a network or rate-limit error. It asks only while the place switch is on (turning it off, or changing the account, drops the waiting positions), never while a recording starts or runs, and never for a place given by a start link. Only the address is added: the recording keeps its time of change, its place in the list and what was already sent to the cloud. A recording never gets a position found for a later one, and no position is looked up after the fact. Send `location` whenever the caller knows the place.

### `pichivoice://v1/session/stop`

`token`, optional `session_id` (default: the recording in progress, or the one whose last words are still written), `return_url`. Pichi answers as soon as the microphone is off and the audio file is saved, usually with `status=stopping&session_id=...&port=...&session_token=...`: the last words are still being recognized, and they follow in the background until `stopped` ends the event stream. The answer is `status=stopped` when the text has ended by then. `port` and `session_token` are there as long as Pichi has a text for this app to read. The key is the one from the start answer; only when Pichi has forgotten the text and reads the recording again is it a new one, so take it from the latest answer. A recording without an audio file (audio saving off) answers once capture has ended, and every stop answers after about 5 seconds at the latest. A client treats both statuses as success. If the recording is already stopping, Pichi only waits. A recording the user has just begun, which Pichi still prepares, is stopped as soon as it runs. A start does not wait for the full text of the last recording, only for its live text: up to 15 seconds, then it answers `busy`. Meanwhile the person sees that Pichi finishes a recording. If the person leaves Pichi before the wait is over, nothing is recorded and the app gets no answer: from the background iOS starts no recording and opens no other app. What is left of the earlier text steps aside for the new recording and is finished after it; the stream of the earlier one stays open until then. Without an audio file nothing can step aside, so the start waits for the full text.

With the `session_id` of a recording that has already ended, the stop link opens it for reading once more, also after a relaunch. This is how a client gets the end it has missed: see [Reading to the end](#reading-to-the-end). Without a `session_id`, or with that of another app's recording, the answer is `not_recording`; a repeated link for one of the last eight recordings that ended since the launch is answered with `stopped` and nothing to read.

### Reading to the end

The last words are not in the text yet when the person presses stop. Pichi recognizes them, checks the whole recording once more and saves it; on an iPad of 2017 this takes 3 to 21 seconds. Everything found meanwhile goes out as before: drafts as `partial`, phrases as `utterance` (a corrected one with its old `id`). When live recognition had fallen behind and Pichi transcribes the recording anew, the earlier phrases come back empty and the new ones have new ids. Then comes `stopped` with `complete: true`: the client now has the text Pichi has saved. `complete` is false when that did not work out: its processing failed, or the recording was deleted.

A recording that breaks off by itself, for example because the microphone is gone, goes the same way. Its state becomes `stopping`, the stream stays open while Pichi makes the text from the saved sound, and `stopped` then carries `state: interrupted` with `complete: true`. So `state` tells how the recording ended, also when it is read again later, and `complete` whether the text is whole. What a client has seen is taken back only by a finished text.

A client

- reads on after its stop link until `stopped`, best from the start of the transcript, because its stream may have broken while Pichi was in front;
- asks iOS for time (`beginBackgroundTask`), since the person may leave it at once, and ends the task in its expiration handler: iOS closes an app that still holds one when the time is up;
- opens the same stop link again when the end did not come or was not `complete`, and replaces what it has with what it then reads. Pichi first finishes a recording that was cut off, for example because Pichi was closed, from its saved sound: the answer is `stopping`, and `stopped` follows. If Pichi is finishing another recording just then, this one comes next; while another one is being recorded it cannot be finished, and `stopped` comes at once with `complete: false`. Until the new reading is `complete`, the client keeps a longer text it already has.

Event numbers keep growing after a recording has been opened again (they then start from the clock, in milliseconds), so an old `after` or `Last-Event-ID` stays valid; reading from the start is simpler and always right.

Only the app that started a recording can open it again, and only until it has [confirmed](#post-v1sessionsidreceivedafterseq) that it has the whole text. A recording that the person began by hand can be stopped by a link, but no app gets a key to it. Pichi remembers the last 50 for each app, with its access, and forgets them when the access is removed. A recording that the person has hidden, deleted or made in Restricted mode is not opened.

iOS gives Pichi about 30 seconds in the background for all this. The end of a recording that Pichi stopped itself needs less, however long the recording is (3-21 seconds on an iPad Pro of 2017). A recording transcribed anew after Pichi was closed can need more: 20 seconds of speech took that iPad about 35 seconds. Then iOS suspends Pichi, and Pichi closes the server just before, so that clients do not wait for a silent one: the stream ends without `stopped`, and connections are refused. The next stop link, or the person opening Pichi, gives it 30 seconds more and the server on the same port, and Pichi goes on where it was. All of Pichi's work shares one background task (`MobileBackgroundTime`), which ends when iOS asks for it: a task begun after that request gets no second one, and iOS would close Pichi with it.

### Link errors (`reason`)

| Reason | Meaning |
|---|---|
| `unauthorized` | Stop link with a missing, malformed, unknown or removed token, a token issued to another return scheme, or a token of another Pichi profile. |
| `busy` | Another recording or meeting activity is running, or Pichi still saves the last recording. Its processing makes room for a new one, as with the Record button. |
| `microphone_denied` | Microphone access is off for Pichi in iOS Settings. |
| `restricted_mode` | Start or stop link while Pichi is in Restricted mode. The access stays and works again when the mode is off. |
| `setup_required` | Pichi's first-run setup is not finished. |
| `unavailable` | Start or stop link while Pichi's private data is hidden or the profile is changing; try again from Pichi's main screen. |
| `start_failed` | The recording could not start (for example the speech model is not ready). |
| `not_recording` | Stop link while nothing records, or with the `session_id` of another recording. |
| `storage_failed` | The access could not be saved in the Keychain. |
| `invalid_title`, `invalid_location`, `invalid_external_id`, `invalid_keepalive_s`, `invalid_session_id`, `unknown_command` | Malformed link. |

## HTTP

The server delivers the text of the current recording. It has no route that starts, stops, renames or lists recordings. Every request is a GET except the two signs.

- Base URL `http://127.0.0.1:<port>`, port 47733 to 47740: Pichi takes the first free one and keeps it while the recording runs. Every start answer names the port. Send the key to that port only: any other app can listen on the neighbouring ones, and a client that tries them hands its key over. When nothing answers on the port, the server is off.
- Every request needs `Authorization: Bearer <session_token>`. The key opens its own recording and nothing else: a recording of another app, one that the user started by hand and the next one of the same app stay closed. It works until the app has [confirmed](#post-v1sessionsidreceivedafterseq) that it has the whole text, and without that until the server forgets the recording. The access `token` belongs into links only; over HTTP it gets 401. So an app that takes the port of a Pichi that is not running receives at most the key of a recording it cannot read there, and never the lasting access.
- One request per connection (`Connection: close`). JSON bodies are UTF-8. Transcript times are seconds from the start of the recording, rounded to milliseconds.
- The server listens on `127.0.0.1` only, not on every loopback address: another app could otherwise bind `127.0.0.1` afterwards and receive the requests with their tokens. It rejects requests whose `Host` is not `127.0.0.1:<port>` or `localhost:<port>`, and rejects any request with an `Origin` header. A web page, including one in the client's own `WKWebView`, cannot use the API; call it from native code.
- Errors: `{"error": "<text>", "code": "<code>"}` with status 401 `unauthorized`, 404 `not_found`, 405 `method_not_allowed`, 409 `keepalive_off` and 409 `not_all_received`, 503 `unavailable`, and before the access check 400 `bad_request` (malformed), 403 `forbidden` (`Host` or `Origin`) and 413 `request_too_large` (larger than 16 KB).
- Pichi keeps at most 32 connections open at a time. For one more it closes the connection that has waited for its request the longest; while all 32 are being answered, the new one is closed at once. A connection that has not sent its complete request within 10 seconds is closed too.
- `{id}` is the `session_id` from the start answer, or `current`, which means the recording of the key. Pichi keeps a recording's text for the API in memory only while it runs, while its last words are written, and for 15 seconds after it ends with `stopped`. Then the server stops and there is no connection; while a newer recording runs, the old key answers 401. This is not Pichi's meeting history, but an app can [open its own recording again](#reading-to-the-end).

### `GET /v1/sessions/{id}/transcript?after=<seq>`

```json
{"complete": false, "degraded": false, "duration_s": 73.412, "external_id": "V-1042", "next_after": 18,
 "partial": {"id": "…", "rev": 3, "text": "Он снижает"},
 "session_id": "5C3B…", "state": "recording",
 "utterances": [{"end": 4.1, "id": "…", "seq": 17, "start": 2.5, "text": "Он снижает риск госпитализаций?"}]}
```

`state`: `starting`, `recording`, `stopping`, then one of the final states `stopped`, `interrupted` (the microphone did not come back, audio capture failed, or iOS closed Pichi while it recorded) or `failed` (it could not start). `degraded` is true while capture runs with a problem Pichi shows in its own banner, and while a call or Siri holds the microphone: the recording then stays `recording`, no text comes, and capture goes on by itself afterwards.

`complete` says that the text is final and the same as in the recording Pichi has saved. It is false while the recording runs and while its last words are still being written.

`external_id` is always present. It is the value this app sent with the start, and `null` when it sent none.

`utterances` are final phrases changed after `after`, one entry per phrase (its latest version), in time order. Pichi finalizes speech as timed words; the API joins the words into a phrase up to a sentence end (`.`, `!`, `?`, `…`), a pause of 1 second or about 240 characters. The phrase takes the id of its first word. A phrase can be revised: a later entry with the same `id` replaces it, when a word is corrected or when more words join a phrase that had no sentence end yet. Its `text` can become shorter or empty when Pichi takes words back, for example when privacy cleanup hides a name; drop an empty phrase. From then on no answer and no resent event carries the earlier text. `partial` is the phrase being spoken now, or `null`; its `rev` grows with every change. A partial's `id` can carry on into the next phrase (some recognizers keep one preview id), so treat each new utterance as the end of the current partial. Pass `next_after` as the next `after`; without `after` the whole transcript comes back.

Words arrive as the person's dictionaries write them (Settings, Dictionary), in phrases and in `partial`, so a misheard medicine can be found by its right name. The dictionaries that were on when the recording started count; words heard while Pichi was still reading them are sent once more. The last word of a `partial` may be only the beginning of one and is written right as soon as it cannot be another word. A recording with private data cleanup is sent as heard. See [Word dictionary](mobile-word-dictionary.md#live-text-for-other-apps).

Long poll: `&wait=<seconds>` (at most 25) holds the answer until something changes. This is the simplest way to follow a recording: one request at a time, always with the last `next_after`.

### `GET /v1/sessions/{id}/events` (Server-Sent Events)

The same transcript as a stream, for the lowest delay. `Content-Type: text/event-stream`. The response starts with a 2 KB comment and `retry: 2000`, so clients that buffer the start of a response deliver the first event at once. Then:

| Event | `id:` | Data |
|---|---|---|
| `state` | seq | `{"seq", "session_id", "state", "degraded"}`; `degraded` is true while capture runs with a problem Pichi shows in its own banner |
| `utterance` | seq | `{"seq", "id", "text", "start", "end"}`; same `id` again means a revision |
| `partial` | none | `{"id", "rev", "text"}`; empty `text` means the phrase ended |
| `stopped` | seq | `{"seq", "session_id", "state", "duration_s", "complete"}`; the last event, after the last words, then the stream ends |
| `ping` | none | `{}` every 15 seconds without other events |

Every event is one line of JSON. Resume with the `Last-Event-ID` header (or `?after=<seq>`): Pichi resends the numbered events after it, each phrase with its current text, so an event that only carried an earlier version of a phrase may be left out. Partials are not numbered: a new connection gets the current one at once, or the empty one that ended it. The stream also ends when the profile changes and when the user removes any connected app, because the server restarts; reconnect then, on the same port. Stop retrying after `stopped`, 401, 404 or about 10 seconds without an answer: the server is off or the access was removed. If `stopped` never came, [read to the end](#reading-to-the-end).

### `GET /v1/status`

```json
{"active_session_id": "5C3B…", "api": 1, "build": "39", "external_id": "V-1042", "keepalive_s": 300,
 "platform": "ios", "port": 47733, "recording": true, "version": "1.0"}
```

For diagnostics, about the recording of the key only. `active_session_id`, `external_id` and `keepalive_s` are always present and `null` once it has ended; `keepalive_s` is also `null` when keep-alive is off.

### `POST /v1/sessions/{id}/received?after=<seq>`

```json
{"session_id": "5C3B…", "state": "stopped"}
```

The caller's sign that it has the whole text. `after` is the last number it received: `next_after` of an answer with a final `state`, or `seq` of the event `stopped`. The key stops working at once, the text leaves the server's memory, and a repeated stop link does not bring it back either; the recording itself stays in Pichi. So only a text that is `complete` can be confirmed: 409 `not_all_received` while the recording goes on or its last words are written, or when there is text after that number: read on and repeat. A repeated confirmation gets 401, like everything else with that key, so a client whose answer was lost is done as well. The request needs no body.

### `POST /v1/sessions/{id}/keepalive`

```json
{"keepalive_s": 300, "session_id": "5C3B…", "state": "recording"}
```

The caller's sign that it is still running: the countdown of [keep-alive](#keep-alive) starts over. The request needs no body, and Pichi ignores one. `keepalive_s` is the period in force; `state` is `recording`, or `stopping` when the recording is ending already. 404 once the microphone is off, also while its text is finished and can still be read. 409 `keepalive_off` when keep-alive is off for this recording. After either there is nothing to repeat.

## Keep-alive

Pichi records on its own, so a recording goes on when the app that started it has crashed or was closed. Somebody then has to end it in Pichi. An app that does not want this sends `keepalive_s` in its start link, and Pichi ends the recording when the app has been silent for that long.

- The mode is on when the start answer carries `keepalive_s`. An older Pichi ignores the parameter, so check the answer before relying on it.
- The countdown starts once the recording runs and Pichi has opened `return_url`. The question to the user and loading the model take nothing from it.
- Two things are a sign: an accepted `POST /v1/sessions/{id}/keepalive`, and a repeated start link with the token and `external_id` of this recording. Each starts the countdown over. A `keepalive_s` in the repeated link replaces the period, or turns the mode on; without one nothing changes.
- Nothing else is a sign: neither reading the transcript, nor a long poll, nor an open event stream, whose connection iOS keeps for an app it has suspended.
- When the period has passed, Pichi ends the recording the way a stop link does. Audio and text are saved, and state and event are `stopped`. Pichi opens no link. The recording's page in Pichi says why it ended.
- Pichi does not blame the app for its own silence. While the server restarts or is closed (Restricted mode) the countdown stands still, and then the app gets the whole period again. The same holds when iOS had suspended Pichi itself.
- So the app goes on giving signs when nobody answers: the countdown runs again as soon as the server is back. A few quick tries, then the usual interval. Only 401, 404 and 409 end the signs, or the app itself when it no longer needs the recording.
- When the user removes the app's access, or hides or changes the profile, the mode ends and the recording goes on until somebody stops it.

iOS suspends the app in the background and on a locked screen, so no sign comes from there. Choose a period of minutes: 300 seconds, with a sign every 60 seconds and one at once when the app returns to the screen, leaves room for a look at another app and for a lost request. A recording that should outlast a longer lock needs a longer period, or no keep-alive.

## When the server runs

The server comes up with a recording, stays while its last words are written, and stops 15 seconds after it ends with `stopped`, so a client that comes late can still read it. Afterwards a [repeated stop link](#reading-to-the-end) brings it up again. While a recording runs, the `audio` background mode keeps Pichi running, so the server answers with the client in front. It runs only when the user has allowed at least one app and Pichi's private data is visible; without a connected app Pichi keeps nothing for the API. An open Pichi without a recording serves nothing.

In Restricted mode Pichi's transcripts open only with the administrator password, so the API is closed as well: recordings made then are not served, and both links answer `restricted_mode`. A recording that began in this mode stays closed to other apps when the mode is switched off during it, because its text also holds what was said before. A stop link can then end it.

Changing or hiding the profile closes every stream and forgets the recordings the API saw. After a recording ends in the background, Pichi asks iOS for time until its text is complete. If iOS stops it earlier, the server closes, and both go on when Pichi returns to the front.

A recording can run without live text, or live text can stop while it goes on, usually with `degraded: true`. A client should show that instead of waiting for text.

In the iOS Simulator `127.0.0.1` is the Mac's own loopback, where Pichi Voice for Mac serves its own Local API on 47733. A simulator app can bind that port next to the Mac app and take over the Mac's requests, so simulator builds never use 47733 and start at 47734. Devices are not affected. Clients must use the port they were given.

## Why iPhone and iPad have a server of their own

Pichi Voice for Mac serves its Local API with FluidVoice's `LocalAPIServer`, and the mobile app does not reuse it. That server is made for a trusted user of the Mac who sends audio: it accepts bodies of hundreds of megabytes, waits half a minute for its one port and cannot stream an answer. Here any app on the device can connect, so a caller must not be able to hold memory or connections before its token is checked, a busy port must not cost the recording its text, and the text has to go out as it is spoken. `MobileLocalAPIServer` does only that, on Network.framework, without a new dependency. Routes, tokens and limits are Pichi's own, and nothing in FluidVoice's files changes for them.

## Access and privacy

- The token is 256 random bits. Pichi stores only its SHA-256 digest with the return scheme, profile and date, in the Keychain of this device (`AfterFirstUnlockThisDeviceOnly`, not synced, not in backups to other devices). Pichi sends a token only in the answer link that created it, never over HTTP, and accepts it only in links.
- The `session_token` of a recording is 256 random bits too. Pichi keeps it in memory only, with the text it opens, and sends it only in answers to links of the app that started the recording. The Keychain outlives a deleted app, so a new installation removes the access given to the one before it.
- Access belongs to the scheme of `return_url` and to the Pichi profile that was visible when it was granted. A start or stop link with the token of one scheme and a `return_url` of another is not accepted. Another profile or workspace does not accept it either.
- `title`, `location` and `external_id` are saved with the recording on the device, and so is the period when keep-alive has ended it. Over HTTP Pichi returns only `external_id` and `keepalive_s`, and only to the app that set them.
- An app reads only recordings that it started, until it has confirmed that it has the whole text. After the end it can [open one again with a repeated stop link](#reading-to-the-end): Pichi keeps the ids of its last 50 unconfirmed ones beside its access, and nothing of their text. The question to the user and the settings page say so.
- Settings > «Подключённые приложения» lists allowed apps and removes them after a confirmation. Removing restarts the server, which closes every open stream; the apps still connected reconnect, and the removed app's next start asks again. Without the last connected app the server stops too, even while a recording runs.
- iOS cannot tell Pichi which app opened a link: any app can claim a URL scheme. The question therefore names the return scheme and no name the caller chose for itself, and the user decides. Universal links for clients are possible future work.
- Any process on the device that has a token or a key can use it. Clients should keep both in their own Keychain.

## Client checklist

- A stop answer of `stopping` or `stopped` is success. The client then [reads to the end](#reading-to-the-end): until the `stopped` event with `complete: true`.
- `LSApplicationQueriesSchemes` includes `pichivoice`, so the client can check that Pichi is installed (`UIApplication.canOpenURL`).
- The client registers its own URL scheme for answers and handles it with `.onOpenURL`, also after a cold launch, and ignores an answer without its one-time value.
- `NSAppTransportSecurity` > `NSAllowsLocalNetworking` = YES, so `URLSession` may use `http://127.0.0.1`.
- Take `port` and `session_token` from each start answer and use no others. Keep both until the whole text is there.
- Take `port` and `session_token` from a stop answer too. Once the text is `complete` and saved, send `POST /v1/sessions/{id}/received`.
- Reconnect the event stream with `Last-Event-ID`, fall back to the long poll, and tell the user when nothing answers any more: the recording may have ended.
- Repeat a request that got no answer about every 2 seconds on the same port, and give up after about 10 seconds, except for the signs of keep-alive. 401 and 404 are final.
- With `keepalive_s`, check that the answer carries it. Send several signs per period and one at once after returning to the screen, also while nobody answers, until the client needs no recording or gets 401, 404 or 409.
- Keep every start's one-time value until its answer comes, also when the user tries again: the first token arrives only once.
- Match keywords and show hints in the client. Pichi sends text only, with the words of the user's dictionaries written right. Count a word once: an `utterance` often takes only the beginning of the partial text, and the next `partial` starts with the rest of it.
- Keep the screen awake while hints are wanted. On a locked device iOS suspends the client; Pichi goes on recording, and the client gets what it has missed when it returns while the recording runs.
- Close the event stream when the client stays in the background, and open it again with `Last-Event-ID`. iOS suspends the client but keeps its connection, and for Pichi an open stream means that somebody reads the text: it goes on recognizing at full speed. Leave the stream open for the second or two that a link to Pichi takes; 10 seconds are enough. A client that misses the very end of a recording opens its stop link again.

## Answering a link quickly

A start or stop link is answered with as little work as possible, because the person is waiting to get back to their app.

- While it answers, Pichi shows one line («Начинаю запись», «Завершаю запись») instead of its screens and does not read the list of recordings. The line stays until the person is back in Pichi; an answer that opens nothing releases it after a moment, and a link that hangs after 10 seconds. Restricted mode, unfinished setup, the first-start question and every failure show the ordinary screen.
- Before the answer to a start: the access check, the recording session, the microphone and the port. The answer leaves as soon as the microphone records, while the meeting is still being saved; a failure after it reaches the app as the events of the recording. The model setup job is skipped when the model files are on disk. The sweep of expired audio reads the whole history, so it waits while a start is asked for or a recording runs, and the model preparation of a launch waits until the links are answered.
- The microphone gets ready (audio session, route, engine) while the meeting is admitted and written. No file is opened and no sound taken until capture starts, and a start that fails or is cancelled gives the microphone and the earlier audio settings back. Media services that are lost or restarted in between get the start a new engine.
- Reading and verifying the model that tells voices apart ahead of the start was tried and left out. On an iPad Pro of 2017 that step got about 130 ms shorter, but the early read took the processor from the microphone and the audio file, and the start as the other app sees it stayed at 1.2 s, or 1.7 s with Pichi closed.
- Before the answer to a stop: the microphone off and the audio file saved. The live text's tail and everything after it run in the background under the same background activity as before.
- The app's log gets one line per link, with milliseconds from the arrival of the link to each step and nothing about the recording, the app or the token: `Local API link command=start outcome=recording readyMs=… sessionMs=… microphoneMs=… portMs=… openMs=…`. `readyMs` is the app ready for the link, `sessionMs` the recording being prepared, `microphoneMs` the microphone running (for a stop: off and the audio saved), `portMs` the server ready, `openMs` the answer handed to iOS. A step that was not reached is left out.
- A start also writes where its own time went, in milliseconds from the beginning of that stage, so the next measurement names the slow step: `Meeting start_timing` (`yield` the previous recording made room, `restored`, `policy`, `permission`, `lease` the audio devices, `admitted`, `teardown`, `created` the record on disk, `live` live text prepared to be handed to capture, `capture` the microphone running), `capture_start_timing` (`writer` the audio file opened, `files` live text handed to the recording, `prepared` the microphone got ready ahead, `input`), `microphone_prepare_timing` and `microphone_start_timing` (`category`, `active` the audio session, `route`, `engine`).
- A launch first looks for interrupted recordings, decoding only the few fields of each record that decide it and loading whole only the recordings that may resume. It reads the dictionaries, the history and checks model files only once no link is being answered and nothing records: model preparation beside a recording takes the models its live text needs.

## Tests

`Tests/test_local_api_docs.py` compares this page and the guide with the code: parameters, reasons, JSON keys, ports and limits.

`MobileLocalAPITests` covers link parsing and every reason a link can fail with, answers, tokens, the event log (phrases, revisions, words taken back, partials, words written by the dictionaries, end of recording), the routes with their access checks, the transcript and long poll, Server-Sent Events framing, replay and a client that stops reading, the first start with its question, later starts, stops, removed access, Restricted mode, a profile change and a forgotten recording with a fake recorder, keep-alive (its sign, countdown and end, another app, removed access, a restarting server, a suspended Pichi), the server that closes before iOS suspends Pichi, and the server itself on 127.0.0.1: loopback only, busy ports, the same port after a restart, streamed answers, idle connections, request and connection limits. `MobileLocalAPIGrantStoreTests` covers where the access is kept: the Keychain of the simulator, one access per app and profile, and a new installation.

`MobileLocalAPILastWordsTests` follows a recording to its end with the real recording store, coordinator, links and routes, and an invented microphone and recognizer: words recognized after the microphone is off, with and without saved audio, a text made only after the recording, and a recording read again after Pichi was closed. What the app received has to equal what Pichi saved.

`MobileLinkLocationTests` covers [the recording's place](#the-recordings-place) from the link to the saved recording, with the real coordinator and location service and an invented position sensor and address search. `MeetingLocationAddressTests` covers the address looked up later, on the Mac, iPhone and iPad.

```bash
PICHI_MOBILE_DESTINATION="platform=iOS Simulator,id=<simulator id>" bash scripts/dev/mobile.sh test \
  -only-testing:PichiVoiceMobileIntegrationTests/MobileLocalAPITests
```
