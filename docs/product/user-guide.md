# Pichi Voice user guide

[Русский](user-guide.ru.md) · [Website](https://pichi.ai/voice) · [Support](../../SUPPORT.md)

## Prepare

[Download Pichi Voice for Mac](https://pichi.ai/voice#download), open the disk image, and drag Pichi Voice to Applications. Open it from Applications to start guided setup. Existing recordings and settings are preserved.

The current Mac package targets Apple Silicon and macOS 15 or later. Mobile builds target iOS/iPadOS 17 or later. Models have additional memory, storage and language requirements. Complete model downloads while online and try a short recording before relying on offline use.

## Voice typing on Mac

1. Grant microphone and Accessibility access.
2. Select a speech model and global dictation shortcut in Settings.
3. Focus the destination field, start dictation and speak.
4. Finish with the configured shortcut and review the text.

Use the personal dictionary for names and terminology. Review learned corrections. Optional text enhancement uses the local or cloud provider you choose.

While correction tracking is active, editing dictated text in its destination field also updates that dictation's History entry. History marks your edits separately from actual dictionary substitutions. Choose **Use model version** beside a substitution to restore only that occurrence to the original recognized wording.

Rejecting a substitution provides negative feedback without deleting the dictionary word or its good pronunciation samples. History reports whether the negative example was saved. Acoustic feedback needs available matching evidence; text-rule feedback prevents the rejected spelling from triggering that rule again. Older entries without recorded substitution details cannot show this origin.

## Meetings on Mac

Start a recording from Recordings. Grant screen/system-audio access for computer-audio recording and check your selected sources.

In recording settings, open **Automation & storage** to choose whether Pichi follows the microphone in a supported call. The setting is on by default and takes effect at the start of each recording. When Pichi detects that you muted yourself in the call, it pauses recording your voice and continues recording computer audio. When you unmute in the call, recording your voice resumes. If you also muted the microphone in Pichi, turn it back on there. Call detection needs Accessibility permission and depends on the conferencing client.

After Stop, review the saved transcript and speaker labels. Processing may refine results after capture stops. Correct participant labels and check generated summaries before sharing.

## In-person recording on iPhone and iPad

Grant microphone access, select a downloaded compatible model and start recording. This records the device microphone, not another iOS application's call audio.

Finish setup and downloads before going offline. Core local recording and compatible local transcription work without a Pichi account. Before an important meeting, try the intended foreground, background and lock-screen use on your actual device and released build.

### Correct words and teach the app

Tap a wrong word in a finished transcript. Choose a suggestion, or choose **Correct** and type the right spelling in place. The app corrects the same mistake in the rest of the recording, remembers the word and writes it right in the next recordings. A word that also exists on its own, such as an ordinary noun, changes only where you tap, and the line at the bottom offers the other places. A dose or another number you change stays in that one place. **Undo** takes the correction back. Corrected words are underlined; tap one to restore what was recognized.

Open **Settings, Dictionary** to see your words, to turn on a ready-made dictionary, or to load your own from a file: a text or CSV file with one word per line. A second column can list how the word is misheard. Such a file starts with the line `word,heard_as`, and its next lines look like `метформин,медформин|метфармин`.

Three dictionaries for Russian speech come with the app and are off until you turn them on: Medicine, Companies and Brands (Russia), and Office Slang with the programs and words of office talk. The last two write a name the way its owner does: `кинь в слак` becomes `Кинь в Slack`, and `купил в магните` becomes `Купил в Магните`, while a magnet on the fridge stays a magnet. Tap a dictionary to see its words.

Dictionaries work offline with every speech model. In Russian speech the app finds misspelled words by sound, also names written in Latin letters: `Кубернетис` becomes Kubernetes. Case forms of such a name and words of other languages are corrected after you fix them once in a transcript or list how they are heard. For an older recording choose **Correct with Dictionary** in its More menu.

## Review and export

Open a saved session in Recordings to read its transcript and play retained audio. Correct automatic speaker labels and verify generated summaries against the transcript. Review which content you export; destination apps and services have their own access and retention controls. See [data handling](privacy.md).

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
