# Privacy and data handling

Pichi Voice provides local recording and compatible on-device speech processing. Data transfer depends on the functions and providers you select. This guide explains product boundaries; the published [mobile privacy policy](https://pichi.ai/voice/privacy) provides the mobile app's policy and contact details. [Русская политика](https://pichi.ai/ru/voice/privacy).

## Local use

Core local recording and transcription do not require a Pichi account. Audio, transcript text, meeting metadata, speaker labels, dictionary entries and supported voice-profile data can be stored on the device. Check audio retention and recording settings before recording.

On iPhone and iPad, turn on **Settings > Privacy > Change voices** to change every speaker’s voice before new audio is written to disk. Playback and audio exports use that version. Earlier recordings keep their original audio. You can change the preference while **Save audio recordings** is off. In that mode, only the transcript is saved. Speech recognition can use the microphone signal in memory. Names, speaking habits and details of the conversation can still identify someone.

On Mac, a file transcript remembers where the file you transcribed is, so that a click on a word can play it. The file itself is not copied. Its location is stored with the transcript on this Mac and goes into a settings backup with it.

Download a compatible local speech model before going offline. Model downloads contact their publishers or hosting services, exposing normal request information such as a network address and requested file. A model download does not require uploading meeting audio to that host.

Local processing does not itself encrypt every exported file or prevent system backups and receiving applications from accessing files under their control.

## Optional network features

Cloud speech or text providers process content you send to them under their policies. Pichi sign-in, selected account features and explicit uploads also use network services. Review the selected provider and upload settings before processing sensitive content.

Optional location or other protected capabilities have their own product settings and OS permissions. Grant only the capabilities you want to use.

## Usage analytics on Mac

A Mac distribution configured for Pichi analytics sends an event to PostHog at the first launch of a version that supports installation analytics, including the first launch after an update from an older version. It sends a random installation ID, app version and whether the app is in guest mode. The installation ID stays the same when you sign in or out. A confirmed change between guest and signed-in mode sends the updated flag with the same ID.

Two switches in **Settings > Dictation > Privacy** control everything else. Both are on by default. If you had turned detailed analytics off in an earlier version, both start off.

**Share daily usage.** One signal a day says that the app was used. It carries the day and a random ID, without the app version or information about your Mac. When starting, stopping, processing or saving a meeting recording, creating a summary or sending feedback fails, the app also sends an error report: where it failed, the error code, the app version and the platform. It contains no error text, and the same failure is reported at most once a day. After the app crashes, the next launch sends a crash report with the crash type and signal, the name of a standard system exception and the app version and build that crashed. It contains no stack trace or crash text.

**Share detailed analytics.** The app shares daily counts of dictations, commands, edits, transcribed files and live recording starts, setup progress, model usage and timing, with the app version and the chip and memory of your Mac. When Year in Review is available, it also shares how often you played it, where you stopped and which slides you opened to share, never what a slide says. For meeting recordings it also shares the supported call service that was detected and whether that was in an app or a browser, which recording suggestion was shown and how you answered it, the recording mode, a length range and how the recording ended, the processing result and stage and whether the transcription was a repeated one, whether microphone sync was on and working, and whether the microphone was muted in the call or in Pichi Voice. An app whose bundle version is marked beta adds daily performance summaries.

The two reports use different random IDs and are not linked to each other. Turning one off deletes its unsent data and its ID from this Mac; turning it on again starts with a new ID. A restored settings backup can turn a report off, never on. The installation event does not depend on these switches.

Usage analytics contains no audio, transcripts, prompts, file names, account
IDs, meeting titles, participants or links.

When you send a message from **Feedback** in an analytics-enabled build, it goes through the same PostHog project to the team's Slack channel. It contains your text and its type, the video call you selected and, if you turn that option on, app, macOS and model versions. A message about a call also names the service, app and mode of your last recording of that day. It gets a new random ID and is not linked to your usage analytics. The in-app analytics privacy panel shows whether the
distribution sends analytics and identifies its configured destination.

An analytics-enabled build may also ask two short questions: how likely you are to recommend Pichi Voice and, after a crash, what you were doing when the app stopped working. Nothing is sent unless you press **Send**. An answer goes through the same PostHog project to the team's Slack channel and contains only your score or text, the app version and the platform. It gets a new random ID and is not linked to your usage analytics. The questions do not depend on the two switches. The number of your recordings and the time a question was last shown, which decide when to ask, stay on your Mac.

When a transcript is ready, an analytics-enabled build may ask how the recording turned out, in a small floating window and on the page of the meeting. Nothing is sent unless you press **Send**; a comment is optional. The rating goes to the same PostHog project and the team's Slack channel with the call service, the app version and the platform. It contains no recording, transcript, meeting title or participants, gets a new random ID and is not linked to your usage analytics. It does not depend on **Share daily usage** or **Share detailed analytics**. The list of meetings already rated or dismissed stays on your Mac.

## Meeting microphones

Mac microphone and computer audio are separate sources. When call microphone sync is enabled, a detected mute in a supported call pauses recording of your microphone. A detected unmute resumes it if Pichi's own microphone control is also on. With sync off, use the microphone control in Pichi to pause recording your voice. Computer audio continues in both cases. Client compatibility, macOS permissions and observation delay affect when Pichi can detect a change.

## Call video on Mac

**Record video** is a trial feature on the page where you start a recording. It is off by default, and a change applies from the next recording. With it on, Pichi Voice also records the picture of the call window, and the screen or window you share in the call, in recordings that capture computer audio, for now only in the Zoom app. The button in the recording controls turns the video off until the end of the meeting, also before the call window has been found. Signing out during a recording ends its video too; the sound goes on.

The video shows what the call window shows: faces, names, chat inside the window and a screen that another participant shares. Windows attached to the call window can get into it too. Nothing new is recorded while the meeting is paused in Pichi; the last picture before the pause stays. Tell the participants about the video.

When you share and Zoom hides the call window, the video shows what you share instead. If the call window stays visible and Pichi has found it, the video keeps showing it. Pichi switches by itself, with a delay of about one to three seconds, and returns to the call window when the sharing ends. If Pichi has not found the call window yet, for example because you were already sharing when the recording began, the video shows what you share until Pichi finds that window, even if you bring it back on screen. This can take about ten seconds.

- **Your whole screen:** the video gets everything visible on that screen, including other programs, Pichi itself and the pointer. Zoom's own windows are left out, and so is Notification Center when macOS lets Pichi identify it.
- **One window:** the video gets only that window, even when other windows cover it. A window that fills the whole screen can be an exception, see below.
- **Part of a screen, several windows or a minimized window:** the last picture stays, and your screen is not recorded. If you switch to this straight from sharing one window, the video can keep showing that window while it stays visible. A window that fills the whole screen can be an exception, see below. The same happens when you minimize the call window without sharing.

Right after you stop sharing a screen, and while the sharing is paused in Zoom, the video can get whatever is open on that screen. After the sharing ends this usually lasts about a second, and up to two or three seconds when Pichi does not follow the call's microphone. A window that fills the whole screen looks to Pichi the same as the screen itself. While it is the only such window, the video gets just that window, without the pointer, even if you share the screen. When you leave or minimize it, or open another window of the same size, the video gets everything visible on that screen, even if you share only the window. Look through the video before you send it to anyone.

There is no video when the meeting is encrypted, which includes automatic sending to a Pichi account, when it removes sensitive data or does not save audio, and in an in-room recording. The video also needs Screen Recording access, Accessibility access to find the call window, and enough free disk space. A missing or failed video does not stop the sound.

The video is stored on this Mac next to the sound of the recording (choose **Reveal Audio** in the meeting menu) and is not encrypted. Other programs with access to your files can read it, and a system backup such as Time Machine can copy it. It is deleted together with the sound: at the end of the **Keep recordings** period, with **Delete Audio** or with the meeting. Pichi Voice does not upload the video. It is not part of audio export, a settings backup, usage analytics or what is sent to a Pichi account.

## Export and support

The receiving app or service controls retention, indexing and synchronization of exported files. Deleting a local recording does not delete copies you exported or uploaded elsewhere.

Review diagnostics and screenshots before sharing. Use synthetic examples in public issues. Never post private voice profiles, recordings, API keys or verification codes. Record and share only conversations you are authorized to process, with any required participant notice.
