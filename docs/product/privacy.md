# Privacy and data handling

Pichi Voice provides local recording and compatible on-device speech processing. Data transfer depends on the functions and providers you select. This guide explains product boundaries; the published [mobile privacy policy](https://pichi.ai/voice/privacy) provides the mobile app's policy and contact details. [Русская политика](https://pichi.ai/ru/voice/privacy).

## Local use

Core local recording and transcription do not require a Pichi account. Audio, transcript text, meeting metadata, speaker labels, dictionary entries and supported voice-profile data can be stored on the device. Check audio retention and recording settings before recording.

On iPhone and iPad, turn on **Settings > Privacy > Change voices** to change every speaker’s voice before new audio is written to disk. Playback and audio exports use that version. Low voices become higher and high voices lower, and the words stay clear. The saved sound is 0.04 seconds later than the speech, and the last 0.04 seconds before a stop are not kept. Earlier recordings keep their original audio. You can change the preference while **Save audio recordings** is off. In that mode, only the transcript is saved. Speech recognition can use the microphone signal in memory. Names, speaking habits and details of the conversation can still identify someone.

On Mac, **Use names from call tiles** is off by default. With microphone sync enabled, you can turn it on for new calls. It uses Accessibility to read participant names and speaking indicators in the bound Google Meet, Telemost or Zoom window. Zoom may also use existing screen recording access to check an outline in a temporary image of that window. This feature never saves or sends images. It keeps a short-lived record of speaking turns in memory. While the recording is paused, it reads no names or speaking indicators. Your own tile marks your voice as You; its name is not saved. If the call does not mark your tile, you can type your name in calls in the meeting settings. It stays in the app's settings on this Mac and is used only for this comparison. Matched names are saved with the transcript and can appear wherever you share that transcript. You can correct them in the meeting. Speaker names, including these, are part of the text that a meeting summary is made from. If a cloud provider creates the summary, it receives them. The [call observation guide](../development/meeting-mute-protection.md#identifying-speakers-from-call-tiles-on-mac) describes the supported surfaces and limits.

On Mac, a file transcript remembers where the file you transcribed is, so that a click on a word can play it. The file itself is not copied. Its location is stored with the transcript on this Mac and goes into a settings backup with it.

Download a compatible local speech model before going offline. Model downloads contact their publishers or hosting services, exposing normal request information such as a network address and requested file. A model download does not require uploading meeting audio to that host.

Local processing does not itself encrypt every exported file or prevent system backups and receiving applications from accessing files under their control.

## Optional network features

Cloud speech or text providers process content you send to them under their policies. Pichi sign-in, selected account features and explicit uploads also use network services. Review the selected provider and upload settings before processing sensitive content.

Optional location or other protected capabilities have their own product settings and OS permissions. Grant only the capabilities you want to use.

### Calendar connections on Mac

In builds with direct connections, you can sign in to Google Calendar, Outlook or Yandex Calendar from Pichi Meet. Apple Calendar is a separate choice. You can record without connecting any calendar.

Pichi Voice asks the service for read access to the calendar list and events. It lists available calendars after sign-in and reads events only from calendars you select. The provider receives calendar identifiers and the requested time range. The app checks invitation fields, including times, locations, descriptions and conference links, on your Mac to find video meetings. It cannot edit events or send invitations.

Only events with a link to a specific meeting room appear. When a recording matches a room, or you choose the event yourself, the app can keep its title, time, room reference and opaque identifiers with that recording. It does not attach the invitation body or guest list from a direct connection.

An automatically imported subject from a direct calendar becomes a generic call label in summary requests and protected transcript exports, including copies prepared for Pichi. The original stays visible in local history. A title you type yourself can be sent. Check any ordinary local exports, file names, notes, speech and video before sharing, since those can still reveal the topic. This change does not rewrite earlier exports or queued copies.

Connection credentials are stored in the Mac Keychain for the current profile. Disconnect in Pichi Meet to stop reads and remove the local credential. If removal fails, access stays paused while you retry. Use **Manage access** at the provider to revoke permission there. Existing recording titles and links remain in your local history until you change or remove them.

### Saving and sharing a meeting

Choosing a window for local video does not upload it. When you explicitly save a meeting to Pichi,
the app sends your selected materials, identifiers for your account, workspace, meeting and request,
and the metadata required for playback. You can preview the materials before confirming. A protected
transcript can still include a title and participant names. Text cleanup does not obscure the picture
or change the voices. Check for sensitive material in the window and in the audio.

Pichi stores the video with mixed audio and prepares a separate audio track for sound-only access.
This action is independent of automatic text delivery and does not request paid analysis.
Sharing is a second choice. A signed-in recipient must still have access to the workspace and an
active grant. Revocation prevents further requests. It cannot recall content a recipient already
received. Removing a local file does not remove a saved server copy.

## Usage analytics on Mac

A Mac distribution configured for Pichi analytics sends an event to PostHog at the first launch of a version that supports installation analytics, including the first launch after an update from an older version. It sends a random installation ID, app version and whether the app is in guest mode. The installation ID stays the same when you sign in or out. A confirmed change between guest and signed-in mode sends the updated flag with the same ID.

Two switches in **Settings > Dictation > Privacy** control everything else. Both are on by default. If you had turned detailed analytics off in an earlier version, both start off.

**Share daily usage.** One signal a day says that the app was used. It carries the day and a random ID, without the app version or information about your Mac. When starting, stopping, processing or saving a meeting recording, creating a summary or sending feedback fails, the app also sends an error report: where it failed, the error code, the app version and the platform. It contains no error text, and the same failure is reported at most once a day. After the app crashes, the next launch sends a crash report with the crash type and signal, the name of a standard system exception and the app version and build that crashed. It contains no stack trace or crash text.

**Share detailed analytics.** The app shares daily counts of dictations, commands, edits, transcribed files and live recording starts, setup progress, model usage and timing, with the app version and the chip and memory of your Mac. When Year in Review is available, it also shares how often you played it, where you stopped and which slides you opened to share, never what a slide says. For meeting recordings it also shares the supported call service that was detected and whether that was in an app or a browser, which recording suggestion was shown and how you answered it, the recording mode, a length range and how the recording ended, the processing result and stage and whether the transcription was a repeated one, whether microphone sync was on and working, and whether the microphone was muted in the call or in Pichi Voice. An app whose bundle version is marked beta adds daily performance summaries.

The two reports use different random IDs and are not linked to each other. Turning one off deletes its unsent data and its ID from this Mac; turning it on again starts with a new ID. A restored settings backup can turn a report off, never on. The installation event does not depend on these switches.

Usage analytics contains no audio, transcripts, prompts, file names, account
IDs, meeting titles, participants or links.

When you press **Send** in **Feedback** in an analytics-enabled build, PostHog receives your message, its type and the selected call service. It may forward the message to the team's Slack channel. Choose **Not about a meeting** to omit call information. Including details adds app and model versions, macOS and, for a call, the detected service and recording mode of today's last recording. No recording or log file is attached.

Each message has a new random ID. **Include profile code** is off by default. If you choose it, the message also includes a short code that lets the team look up your detailed analytics. The code is available only with detailed analytics enabled. It does not identify the separate daily or installation reports. Turning off detailed analytics does not remove messages you already sent.

An analytics-enabled build may also ask two short questions: how likely you are to recommend Pichi Voice and, after a crash, what you were doing when the app stopped working. Nothing is sent unless you press **Send**. An answer goes through the same PostHog project to the team's Slack channel and contains only your score or text, the app version and the platform. It gets a new random ID and is not linked to your usage analytics. The questions do not depend on the two switches. The number of your recordings and the time a question was last shown, which decide when to ask, stay on your Mac.

When a transcript is ready, an analytics-enabled build may ask how the recording turned out, in a small floating window and on the page of the meeting. Nothing is sent unless you press **Send**; a comment is optional. The rating goes to the same PostHog project and the team's Slack channel with the call service, the app version and the platform. It contains no recording, transcript, meeting title or participants, gets a new random ID and is not linked to your usage analytics. It does not depend on **Share daily usage** or **Share detailed analytics**. The list of meetings already rated or dismissed stays on your Mac.

## Meeting microphones

If computer sound is off, the microphone records independently of the mute button in a call. Switch the microphone off in Pichi Voice if you want a silent video. With a microphone-free screen recording, any selected computer sound is part of the movie and remains until you delete the recording. An exported copy stays where you saved it.

Window capture follows the chosen window. A change of title stops capture, but two browser tabs can use the same title. For privacy, keep the tab you want in its own window. Capturing an entire display or application can include other visible content.

Mac microphone and computer audio are separate sources. When call microphone sync is enabled, a detected mute in a supported call pauses recording of your microphone. A detected unmute resumes it if Pichi's own microphone control is also on. With sync off, use the microphone control in Pichi to pause recording your voice. Computer audio continues in both cases. Client compatibility, macOS permissions and observation delay affect when Pichi can detect a change.

## Call video on Mac

Video of the call window is off by default. With it on, a recording that captures computer audio also gets the picture of the call window in the Zoom, Microsoft Teams and Webex apps, and of the call page of Google Meet, Yandex Telemost, Microsoft Teams, Webex, Kontur.Talk and MTS Link in Chrome. Other browsers are not supported. In all of them except the Webex app it also gets the screen or window you share in the call. A source you choose by hand is recorded instead.

To turn it on for all recordings, open **Settings > Pichi Meet > Automation & storage** and turn on **Record the call window automatically**. **Record video** on the page where you start a recording is for the next recording of a call only, also when you start that recording from the notification about a call. After it the switch returns to the setting. The prompt where you choose the sound and the microphone has the same checkbox for its recording. Neither changes the setting. A change of the setting does not stop the video of the current recording. During a recording, the button in its controls turns the video off until the end of the meeting, also before the call window has been found.

The video shows what the call window shows: faces, names, chat inside the window and a screen that another participant shares. Pichi finds the window by the call buttons in it, which needs Accessibility access. It follows this window when its title changes, and finds the window again when the call moves to another one. Tell the participants about the video.

In Chrome the video gets only the page of the call, without the tabs, the address bar and other pages. It gets everything on that page. In Teams this includes the chats and other sections you open in the same tab during the call, also those that have nothing to do with it. In Teams and Webex Pichi records the page only while it sees the button that leaves the call. Without this button new pictures stop and the last one stays. While you look at another tab, the last picture stays. Pichi checks the page before and after each picture, so new pictures get into the video about half a second late or not at all when it is in doubt. The small window that Chrome opens over other programs is not in this picture. When you share a whole screen, it is visible there like everything else.

When you share from a call in Chrome, the video shows what you share instead of the call page, also while you look at another tab. One shared window is recorded alone. For a shared tab only its page is recorded, without the tabs and the address bar, while that tab is open in its window. Other pages you open in the same tab are recorded too when Chrome keeps the page in place. Otherwise the video returns to the call page. When you go back to the call, the video shows the call page, and on a third tab the last picture stays. With a whole screen, everything visible on it gets into the video, including all windows of Chrome, Pichi itself and the pointer. Notification Center is left out when macOS lets Pichi identify it. Pichi recognizes a shared tab, window or screen only when the sharing begins during the recording. A shared screen also needs macOS 27 or later and a single monitor. Otherwise, or when Pichi is not sure what is shared, the video keeps showing the call page. Pichi recognizes a shared tab by the bar that Chrome puts above its pages, not by its address or title. It looks for this bar only after you choose a tab in the sharing window of Chrome. If you move the sharing to another tab with the button in that bar, the video returns to the call page. After the sharing ends, the video returns to the call page.

The rest of this section up to the end of the recording is about the apps. When you share and Zoom or Teams hides the call window, the video shows what you share instead. If the call window stays visible and Pichi has found it, the video keeps showing it. Pichi switches by itself, with a delay of about one to three seconds, and returns to the call window when the sharing ends. The last picture stays during the switch. If you were already sharing when the recording began, the video shows what you share until Pichi finds the call window. After that window is back on screen, this can take about ten seconds.

- **Your whole screen:** the video gets everything visible on that screen, including other programs, Pichi itself and the pointer. The windows of Zoom or Teams are left out, and so is Notification Center when macOS lets Pichi identify it.
- **One window:** the video gets only that window, even when other windows cover it. A window that fills the whole screen can be an exception, see below.
- **Part of a screen, several windows or a minimized window:** the last picture stays, and your screen is not recorded. If you switch to this straight from sharing one window, the video can keep showing that window while it stays visible. A window that fills the whole screen can be an exception, see below.

Right after you stop sharing a screen, and while the sharing is paused in the call, the video can get whatever is open on that screen. After the sharing ends this usually lasts about a second, and up to two or three seconds when Pichi does not follow the call's microphone. A window that fills the whole screen looks to Pichi the same as the screen itself. While it is the only such window, the video gets just that window, without the pointer, even if you share the screen. When you leave or minimize it, or open another window of the same size, the video can get everything visible on that screen, even if you share only the window. Look through the video before you send it to anyone.

The video ends when you stop the recording, not when the call ends. Until then the call window can stay in the picture after the call, and the next call in the app goes into the same file. In Chrome the last picture of the call page can stay instead, and a second call with another address does not get into the video of the same recording. Calls in Teams can have the same address, so the next one in that tab can get into it. Stop the recording when the call is over.

Nothing new is recorded while the meeting is paused in Pichi. The last picture before the pause stays, and the video continues when you resume. Video from a source you chose by hand ends at a pause.

There is no video when the meeting is encrypted, hides saved voices or sensitive data, or does not save audio. The video also needs Screen Recording access and space within the video limit. The recording controls say why there is no video. A missing or failed video does not stop the sound.

The video is stored on this Mac in the folder of the recording and is not encrypted. Other programs with access to your files can read it, and a system backup such as Time Machine can copy it. The **Keep recordings** period and **Delete Audio** remove the sound and leave the video. It goes when you delete the video, delete the meeting or clean up videos in the settings. Pichi Voice does not upload the video by itself. Saving a meeting to Pichi or sharing a recording can include it, as described above.

**Delete video** on the page of a finished meeting asks for confirmation and permanently removes the video of this meeting from this Mac, also when you chose its source by hand or when the video was interrupted or damaged. A meeting whose recording or transcription was interrupted or failed has no such button until its transcription succeeds. To remove its video before that, delete the meeting. The audio and the transcript stay. It is not available while the meeting is recorded, transcribed or waiting for its transcript. Close the player first: a video cannot be deleted while the meeting is being played or downloaded, or while a copy with sound is being prepared for sharing. A screen recording without a meeting has no such button: delete the whole recording. Copies you downloaded or shared, and system backups, stay where they are.

You start the cleanup in the settings yourself. It removes several videos at once and offers only completed meetings that ended more than 7 days ago, have a complete transcript and a video that was saved to its normal end.

## Export and support

The receiving app or service controls retention, indexing and synchronization of exported files. Deleting a local recording does not delete copies you exported or uploaded elsewhere.

Review diagnostics and screenshots before sharing. Use synthetic examples in public issues. Never post private voice profiles, recordings, API keys or verification codes. Record and share only conversations you are authorized to process, with any required participant notice.
