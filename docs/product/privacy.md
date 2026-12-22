# Privacy and data handling

Pichi Voice provides local recording and compatible on-device speech processing. Data transfer depends on the functions and providers you select. This guide explains product boundaries; the published [mobile privacy policy](https://pichi.ai/voice/privacy) provides the mobile app's policy and contact details. [Русская политика](https://pichi.ai/ru/voice/privacy).

## Local use

Core local recording and transcription do not require a Pichi account. Audio, transcript text, meeting metadata, speaker labels, dictionary entries and supported voice-profile data can be stored on the device. Check audio retention and recording settings before recording.

On iPhone and iPad, turn on **Settings > Privacy > Change voices** to change every speaker’s voice before new audio is written to disk. Playback and audio exports use that version. Earlier recordings keep their original audio. You can change the preference while **Save audio recordings** is off. In that mode, only the transcript is saved. Speech recognition can use the microphone signal in memory. Names, speaking habits and details of the conversation can still identify someone.

Download a compatible local speech model before going offline. Model downloads contact their publishers or hosting services, exposing normal request information such as a network address and requested file. A model download does not require uploading meeting audio to that host.

Local processing does not itself encrypt every exported file or prevent system backups and receiving applications from accessing files under their control.

## Optional network features

Cloud speech or text providers process content you send to them under their policies. Pichi sign-in, selected account features and explicit uploads also use network services. Review the selected provider and upload settings before processing sensitive content.

Optional location or other protected capabilities have their own product settings and OS permissions. Grant only the capabilities you want to use.

## Usage analytics on Mac

A Mac distribution configured for Pichi analytics sends an event to PostHog at the first launch of a version that supports installation analytics, including the first launch after an update from an older version. It sends a random installation ID, app version and whether the app is in guest mode. The installation ID stays the same when you sign in or out. A confirmed change between guest and signed-in mode sends the updated flag with the same ID.

The app also sends one daily activity
signal to PostHog with a random local app profile ID, the app version and
basic system information, buffered until the local week ends. When starting,
stopping, processing or saving a meeting recording, creating a summary or
sending feedback fails, the app sends an error report with the same profile ID,
app version and system information, where it failed and the error code. It
contains no error text, and the same failure is reported at most once a day.
After the app crashes, the next launch sends a crash report with the same
profile ID, app version and system information, the crash type and signal, the
name of a standard system exception and the app version and build that crashed.
It contains no stack trace or crash text.
An analytics-enabled app whose bundle version is marked beta also sends
daily performance summaries. By default it also shares usage counts for dictation, files and live recording
starts, setup progress, model usage and timing. For meeting recordings it
also shares the supported call service that was detected, how you answered
the recording suggestion, a recording length range, the processing result and
stage, and whether call mute was detected. To stop sharing them, turn off **Share Detailed
Anonymous Analytics** in Settings. Turning it off removes pending detailed
metrics from this Mac. Installation events, the daily activity signal, error
and crash reports and any enabled beta signal continue.

An analytics-enabled build may also send technical log entries about meetings to
Grafana Cloud in the EU. When recording, processing or summarizing a meeting
fails, or after a crash, an entry names the step, the error code and the app
version. By default the app also sends entries about how recording and processing
went: capture, microphone and mute states, durations, and when a call was
detected and a recording suggested, including calls you do not record. A call
app is named only if it is a supported call service. Entries carry the same random
profile ID as usage analytics and a shortened random meeting ID. They contain no
error text, device names, file paths or links. Turning off **Share Detailed
Anonymous Analytics** leaves only the failure and crash entries and removes the
others that are waiting on this Mac. Entries that cannot be sent are deleted after
six days.

Usage analytics and meeting log entries contain no audio, transcripts, prompts, file names, account
IDs, meeting titles, participants or links.

When you send a message from **Feedback** in an analytics-enabled build, it goes through the same PostHog project to the team's Slack channel. It contains your text and its type, the video call you selected and, if you turn that option on, app, macOS and model versions. A message about a call also names the service, app and mode of your last recording of that day; the form shows this text before you send it. Each message gets a new random ID. In a build that sends meeting log entries, the message also carries a short app profile code, the first eight characters of the random profile ID. The form shows the code and includes it by default. With it the team can link your message to the usage analytics, meeting log entries and other coded messages of the same app profile. Turn off **Include a code for finding log entries** in the form to send the message without this link. The log itself is never attached. The in-app analytics privacy panel shows whether the
distribution sends analytics and identifies its configured destination.

An analytics-enabled build may also ask two short questions: how likely you are to recommend Pichi Voice and, after a crash, what you were doing when the app stopped working. Nothing is sent unless you press **Send**. An answer goes to the same PostHog project and contains only your score or text, the app version and the platform. It gets a new random ID and is not linked to your usage analytics. The questions do not depend on **Share Detailed Anonymous Analytics**. The number of your recordings and the time a question was last shown, which decide when to ask, stay on your Mac.

## Meeting microphones

Mac microphone and computer audio are separate sources. When call microphone sync is enabled, a detected mute in a supported call pauses recording of your microphone. A detected unmute resumes it if Pichi's own microphone control is also on. With sync off, use the microphone control in Pichi to pause recording your voice. Computer audio continues in both cases. Client compatibility, macOS permissions and observation delay affect when Pichi can detect a change.

## Export and support

The receiving app or service controls retention, indexing and synchronization of exported files. Deleting a local recording does not delete copies you exported or uploaded elsewhere.

Review diagnostics and screenshots before sharing. Use synthetic examples in public issues. Never post private voice profiles, recordings, API keys or verification codes. Record and share only conversations you are authorized to process, with any required participant notice.
