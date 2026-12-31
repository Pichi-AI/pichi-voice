# Pichi Voice user guide

[Русский](user-guide.ru.md) · [Website](https://pichi.ai/voice) · [Support](../../SUPPORT.md)

## Prepare

[Download Pichi Voice for Mac](https://pichi.ai/voice#download), open the disk image, and drag Pichi Voice to Applications. Open it from Applications to start guided setup. Existing recordings and settings are preserved.

The current Mac package targets Apple Silicon and macOS 15 or later. Mobile builds target iOS/iPadOS 17 or later. Models have additional memory, storage and language requirements. Complete model downloads while online and try a short recording before relying on offline use.

## Voice typing on Mac

1. Grant microphone and Accessibility access.
2. Select a speech model in **Speech & AI** and a dictation shortcut in **Settings > Shortcuts**.
3. Focus the destination field, start dictation and speak.
4. Finish with the configured shortcut and review the text.

Use the personal dictionary for names and terminology. Review learned corrections. Optional text enhancement uses the local or cloud provider you choose.

Correct a misrecognized name or term right in the field that received the dictation. Pichi Voice saves the word to the personal dictionary, corrects the same word elsewhere in that dictation and shows each correction as one line in a small window. The arrow in the line undoes the save and puts the words in the text back; the book opens the dictionary. If the dictionary already has the word, the new spelling is added to it. An automatic replacement for later dictations is created only when the recognized spelling is not a known word and sounds close to the correction. Otherwise only the word is saved, and the window says so. The window appears once the word is finished: you moved the cursor away, typed a punctuation mark, sent the message or paused. A word or first name that you replaced with one of another meaning ("Tuesday" for "Monday"), or gave another ending, changes only where you corrected it. The other places also change in formatted message fields, such as those of Claude or Slack, and the formatting stays. A word right before a line break stays there as it is. If a field does not take the change, or you start the next dictation at once, the app leaves the other places alone and warns about it.

While correction tracking is active, editing dictated text in its destination field also updates that dictation's History entry. History marks your edits separately from actual dictionary substitutions. Choose **Use model version** beside a substitution to restore only that occurrence to the original recognized wording.

Rejecting a substitution provides negative feedback without deleting the dictionary word or its good pronunciation samples. History reports whether the negative example was saved. Acoustic feedback needs available matching evidence; text-rule feedback prevents the rejected spelling from triggering that rule again. Older entries without recorded substitution details cannot show this origin.

## Meetings on Mac

You can detect supported calls, record sound and a selected window, transcribe and distinguish speakers without a browser extension. On Mac, Pichi Voice can follow the local microphone control when the meeting app exposes it. When a browser hides the controls, Pichi may miss a change. To keep your own voice out of a recording, pause your microphone in Pichi Voice.

### Connect Chrome (optional)

Open **Settings > Pichi Meet > Integrations > Browser extension (optional)** or search Settings for **Chrome**. Click **Install in Chrome** and confirm the extension in the Chrome Web Store. The Mac app prepares the local connector for your user account. If it is already prepared, use **Open Chrome Web Store** to add the extension in the current profile. A separate developer installation is left intact.

Open the Pichi Voice extension during a Google Meet or Yandex Telemost call and choose **Select this meeting**. For Kontur Talk, this also requires a version of the extension and Mac app that supports selecting a room on your organization's site. Keep one meeting open. Select it again after a reload or a room change. A delivery receipt alone cannot confirm that recording followed a mute. Check the microphone in Pichi Meet. You can pause your microphone in the Mac app even while the call continues. [How the extension works](../../tools/meeting-browser/README.md) · [Privacy](../../tools/meeting-browser/store/PRIVACY.md)

### Find upcoming calls

In Pichi Meet, choose **Connect**. If **Connect directly** is available for Google Calendar, Outlook or Yandex Calendar, sign in and select the calendars you want to check. Apple Calendar is optional. A provider may grant read access across your account. Pichi requests events only from calendars you select.

Only invitations with a link to a specific video room qualify. A matching recording can keep the title, time and room on your Mac. An invitation alone cannot start recording or identify who spoke. Disconnect a calendar account in Pichi Meet settings to stop reads. To revoke permission at the provider, choose **Manage access**. Existing recordings remain in your history. [Calendar privacy](privacy.md#calendar-connections-on-mac)

### Record and play a meeting

In **Pichi Meet**, choose **Start recording**. Select a microphone, computer sound and, optionally, video. For a call, select the calling app as the sound source. Grant macOS access to the selected sources. If you turn computer sound off, the microphone records independently of the mute button in the call.

**Video** starts off. Choose a display, region, window or app. Keep a meeting tab in its own window. Two tabs with identical titles in one window cannot be distinguished. Recording an entire display can include other apps. Use the settings button to change video quality or the three-second countdown. With the microphone off, choose video and optionally add computer sound. Audio-only recording requires a microphone.

For calls with video, save audio to files. Video is unavailable in memory-only mode or when local encryption, voice masking or transcript cleanup is enabled for capture. While the selected window shows another tab or page, the video is on hold and continues when the page returns. You can also choose **Record what it shows now**. If the window closes or the video budget runs out, the video ends. The recording shows both states. The microphone and computer audio can continue after the picture stops. Open the recording in Pichi Meet history to watch or download it. **Delete video** there removes only the video and keeps the audio and transcript.

To record the window of a call without choosing it, turn on **Record video** on the page where you start the recording or in the prompt where you choose the sound. It works in the Zoom, Microsoft Teams and Webex apps, for Google Meet, Yandex Telemost, Microsoft Teams, Webex, Kontur.Talk and MTS Link in Chrome, and when computer sound is recorded. Other browsers are not supported. In Chrome only the call page is recorded, and the last picture stays while you look at another tab. In Teams in Chrome the video gets the whole tab, including the chats you open in it during the call. The choice is for the next recording only, also when you start it from the notification about a call. For every recording, open **Settings > Pichi Meet > Automation & storage** and turn on **Record the call window automatically**. It is off at first. Pichi finds the window of the call, follows it when its title changes and waits while there is none. When you share your screen or a window and Zoom or Teams hides the call window, the video shows what you share and then returns to the call. With a whole screen shared, everything visible on it gets into the video. For calls in Chrome, a shared tab, window or screen is recorded too when you start sharing it during the recording. A screen also needs macOS 27 or later and a single monitor. A second call with another address does not get into the video of the same recording. In the Webex app the video does not show what you share. It needs Accessibility and Screen Recording access. A source you choose by hand is recorded instead. The recording says why there is no video yet. The video ends when you stop the recording, not when the call ends. [What the video contains](privacy.md#call-video-on-mac)

**Pause** ends the selected window video and silences both audio tracks. An automatically found call window keeps its last picture and continues after **Resume**. **Resume** restores
audio subject to the microphone controls. It does not restart the video of a source chosen by hand. In the sharing preview,
check where the picture ends before sending a recording with later audio.

In **Settings > Pichi Meet**, open **Automation & storage** to choose whether Pichi follows the microphone in a supported call. The setting is on by default and takes effect at the start of each recording. When Pichi detects that you muted yourself in the call, it pauses recording your voice and continues recording computer audio. When you unmute in the call, recording your voice resumes. If you also muted the microphone in Pichi, turn it back on there. Call detection needs Accessibility permission and depends on the conferencing client.

After Stop, review the saved transcript and speaker labels. Processing may refine results after capture stops. Correct participant labels and check generated summaries before sharing.

Click a word to listen from it: the recording plays, and its player opens at the bottom of the page. History does the same when the audio of a dictation was saved: **Save Audio With History** in Settings is off at first. A file transcript made in version 0.8.0 or later does it while the file you transcribed can be found and is unchanged. **Approximate place** in the player means that the time of this word is not known, as in entries from an older version, and the sound begins near it. While you dictate or record a meeting, a click only chooses the word, and a recording that was playing pauses, because the microphone would hear it. The buttons of the player and **Audio** still work then. Words you searched for are marked in the text, which opens at the first of them.

To correct the text, double-click a word or drag across a phrase, type the right one and press Return. Escape or the cross keeps the text as it was. File transcripts are corrected the same way, and in History only the original transcription. To copy a piece without correcting it, click where it begins and Shift-click where it ends, or click a paragraph three times, then press Command-C.

Without a pointer, press Tab to reach a paragraph and choose a word with the arrow keys. Space listens from it and pauses. Return corrects it. Hold Shift with the arrow keys for a phrase.

## In-person recording on iPhone and iPad

Grant microphone access, select a downloaded compatible model and start recording. This records the device microphone, not another iOS application's call audio.

Finish setup and downloads before going offline. Core local recording and compatible local transcription work without a Pichi account. Before an important meeting, try the intended foreground, background and lock-screen use on your actual device and released build.

### Listen along

Play a transcript from any paragraph: the recording goes on to its end, or until you pause it. The phrase you hear is highlighted, and the page moves with the speech unless you scroll away. Tap any other word to go on from there, or drag the slider, which covers the whole recording. To correct words, pause first.

### Correct words and teach the app

Tap a wrong word in a finished transcript. Choose a suggestion, or choose **Correct** and type the right spelling in place. The app corrects the same mistake in the rest of the recording, remembers the word and writes it right in the next recordings. A word that also exists on its own, such as an ordinary noun, changes only where you tap, and the line at the bottom offers the other places. A dose or another number you change stays in that one place. **Undo** takes the correction back. Corrected words are underlined; tap one to restore what was recognized.

Open **Settings, Dictionary** to see your words, to turn on a ready-made dictionary, or to load your own from a file: a text or CSV file with one word per line. A second column can list how the word is misheard. Such a file starts with the line `word,heard_as`, and its next lines look like `метформин,медформин|метфармин`.

Three dictionaries for Russian speech come with the app and are off until you turn them on: Medicine, Companies and Brands (Russia), and Office Slang with the programs and words of office talk. The last two write a name the way its owner does: `кинь в слак` becomes `Кинь в Slack`, and `купил в магните` becomes `Купил в Магните`, while a magnet on the fridge stays a magnet. Tap a dictionary to see its words.

Dictionaries work offline with every speech model. In Russian speech the app finds misspelled words by sound, also names written in Latin letters: `Кубернетис` becomes Kubernetes. Case forms of such a name and words of other languages are corrected after you fix them once in a transcript or list how they are heard. For an older recording choose **Correct with Dictionary** in its More menu.

## Review and export

Open a saved session in Recordings to read its transcript and play retained audio. Correct automatic speaker labels and verify generated summaries against the transcript. Review which content you export; destination apps and services have their own access and retention controls. See [data handling](privacy.md).

### Save a meeting and share it with a colleague

This feature requires a Pichi workspace with recording sharing enabled. Sign in to the workspace
before recording. Guest recordings stay on the device.

1. Open a completed meeting and choose **Save to Pichi**. Choose the materials to upload.
   A video includes the mixed audio. The protected transcript is a separate choice.
2. Select **Preview**. Check the size, picture, voices, names and text. Confirm **Save to Pichi**
   to put the meeting in your private history. This step grants nobody else access.
3. Choose **Share via Pichi**, select a colleague in the same workspace and choose the materials
   they may open. Check the expiry date, choose **Grant access** and copy the link.
4. To end access, revoke that link. The recording stays in your history. **Delete from Pichi**
   removes the server copy and ends all its links. The local copy follows its own retention settings.

See [what leaves your device](privacy.md#saving-and-sharing-a-meeting).

## Troubleshooting

| Symptom | Check |
| --- | --- |
| No microphone audio | OS permission, selected input and Pichi microphone control |
| No computer audio | Screen/system-audio permission and selected source |
| Dictation does not insert | Accessibility permission and destination focus |
| Local processing fails to start | Model download, language compatibility, memory and storage |
| No network | Fully downloaded local model and local processing settings |
| Wrong word or speaker | Correct the result and check model/language selection |

Follow the [support guide](../../SUPPORT.md) if the problem remains. Do not post private audio or unredacted diagnostics.

## Repeat the initial setup

Open Help at the bottom of the sidebar and choose Replay onboarding. The setup steps appear again. Recordings, dictionary, voice profile, downloaded models and other preferences stay in place. Existing macOS permissions remain granted.

To check reinstallation, quit the app, drag it from the DMG to Applications again, and open it. Then replay onboarding from Help. You do not need to remove data folders or run a cleanup script. Keep a backup of your data before this check.
