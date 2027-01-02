# Recording reliability

File-backed capture owns the original audio. Recognition, attribution, metadata,
indexing and publication are optional consumers. Their failure must not end the
physical recording, delete PCM, or make the next valid buffer inadmissible.
This product requirement was explicitly confirmed on November 11, 2026.

## Optional window video on macOS

On the Mac recording page, choose microphone, computer sound and video independently.
A microphone recording runs through the existing session coordinator, including a
room recording with video and no computer sound. The camera is not an input.
Without a microphone, this page requires a video source. The local movie may be
silent or include the selected computer sound. Both routes use the same screen
source, bounded mailbox, writer and profile history. See [the recording file](recording-format.md#optional-window-video-on-macos).

Video starts off. Open the video picker explicitly to choose a display, a region
in local display points, a window or an application's windows on one display.
The short recording prompt retains its narrower call-window choice.
The selected screen and window identity are transient. A refresh must never
select the first item automatically. The video countdown defaults to three
seconds, with five seconds or no delay available. Cancelling, leaving the page,
losing admission or changing a source during countdown must not start capture.

Audio may follow a call across windows and processes. A source chosen by hand uses a fixed
ScreenCaptureKit filter, with no child windows for a single-window capture and
no recovery to another source. Verify the selected window ID, owner, process
start and title even if either sound input is off. A closed window or another
process ends window video. A different title puts video on hold. The last
admitted picture stays until the title returns or the user confirms the visible
window's new, nonempty title. This also applies to Google Meet. A shared title
prefix cannot prove that two pages belong to the same room.
For single-window recording, check the title on the callback queue even between
pictures. A frame can arrive after another page has already disappeared. Hold at
most one new surface outside the encoder until two later checks agree. A repeat
must never advance the movie past this picture while it is waiting. A change,
an unreadable title or a gap in observation drops the unconfirmed picture.
When the same title is visible after a gap, reject late callbacks from the
gap and continue with the next fresh picture. Matching titles cannot rule out a
switch and return during a missed reading (45 ms or more). Allow repeats of the
last approved picture while no candidate is waiting. Only 350 ms of continuously
observed silence after a discarded picture indicates a lost still slide. New
pictures and further gaps reset that timer. For a lost still slide, restart the
selected stream to obtain a fresh frame.
The title check only runs during window video, including a window recorded
without microphone audio. It does not increase the video frame rate.
A hold survives frame replacement and asynchronous storage checks. After a
hold, reopen the stream and discard queued pictures from before the return.
A window on another Space remains selected. The recording shows a held or
missing video. Diagnostics distinguish title changes, hidden or unreadable
windows and late readings. The closing summary counts successful writer appends
(including repeats), the longest gap between them in milliseconds and pictures
discarded for late readings. It contains no window title, application or size.
A window ID and title cannot distinguish two browser tabs with the same title
or a switch that leaves no observable change between readings.
Use a dedicated window when only one tab should be visible. When computer sound is off,
call mute does not control the room microphone. Warn before recording it with video.
Memory-only and encrypted recordings never create video files.

### Automatic call window

When it is on, a recording that captures computer audio and has no source chosen by hand gets
`MeetingCallWindowVideoSource`. `SettingsStore.meetingVideoEnabled` is the general setting, off
by default. The switch on the recording page is a choice for the next recording of a call, wherever
it starts. `MeetingNextVideoChoice` keeps it in memory for the current profile until that
recording begins or the setting is changed. `MeetingCaptureConfiguration.recordsCallWindow` is the
choice made in the prompt that offers the sources, for its recording alone. The prompt wins over
the page and the page over the setting, and neither changes the setting. All are read
once when the recording begins. While the video is off there is no video status and no
Accessibility request.

A chosen source always wins, and its behavior does not change. Privacy, storage, profile and
permission checks are the same for both. `verify` checks Screen Recording access every time and
ends the video with `permission` once it is taken away.

A communication module opts in with `allowsCallWindowVideo`. `MeetingCallObservationService`
owns the search schedule: every two seconds, and every ten seconds after half a minute or once
the window is found. If the recorded application has no such module, the search never starts and
the recording says so. The window is identified by number, process and bundle, never by title,
because a call renames its window. When the recording began from a detected call, the window of that call
is read first and must show the call buttons like any other. The windows of a program are read one by one, so a heavy window
cannot use up the reading limits of the others. A window that gives no answer is skipped; for a detected window
the search waits twice before it takes another one. Windows with the same frame are told apart by their titles,
and without them the whole program is read at once. The chosen window is left for another one of the program
only when it was read without call buttons and the other one shows the call. Ambiguous calls are not recorded.

While the person shares and the call window is hidden or not found yet, the source captures what is
shared. The module's optional `sharingFrameTitle` names the frame that the call program draws around it.
Without that title, sharing is not recorded. The check runs on the same schedule, at most once a
second. A frame that matches one window gives that window alone. Otherwise a frame that
matches one display gives the display with the pointer, without the windows of the call program and
Notification Center. Anything else is not captured, and the last picture stays.
A window already shared stays the source while it is visible, because the frame lags behind a moved
window. The frame cannot tell a window that fills the display from the display itself.
[Privacy](../product/privacy.md#call-video-on-mac) says what can get into the picture.

A module opts in to the page of a browser call with `allowsCallPageVideo` and names the browsers in
`callPageVideoBrowsers`: Google Meet, Telemost, Teams, Webex, Kontur.Talk and MTS Link, in Chrome only. The stream captures the area of the page inside its
window. The address and the title change before the picture does, so `MeetingVideoPageGate` holds each picture until the
same page element has been seen at least half a second before and after it. A doubt, a missed check or a late answer to a
browser notification drops the held pictures and opens the stream anew. The page is checked four times a second while
pictures wait and once a second otherwise, on the schedule of `MeetingCallObservationService`. A page that is not shown is
searched for only by the same address, so a second call with another address does not get into the same movie. With several
pages of call services open, the one with the call buttons is taken, and only when every such page gave an answer.

Teams and Webex can show chats at the address of the call after it ends. Their modules set `callPageEndsWithLeaveButton`:
a check then also needs the same Leave button in its place, and a page without it counts as not shown. A button that was
drawn anew is found by the next search. Teams also has a `callVideoModule`, stricter rules that only the reader of video
uses: a call is known by the page identifier `hangup-button`, never by the word on a button.

`MeetingVideoBrowserShareSelector` tells what the page shares, without reading translated words. The signs are data of
the browser: a bar whose title contains the host of the call, the 66 x 20 mark that macOS puts on a captured window, and
the Control Center window that covers a monitor while a screen is being chosen. A mark on the call window comes from our
own capture and is ignored. What a bar shares is decided once. A window needs a new mark within two seconds of the bar.
A shared screen needs the Control Center window just before the bar, no new mark of any window, macOS 27 and a single monitor. A bar
that is already there in the first list, so sharing that began before the recording, leaves the call page. Pictures of
what is shared pass the same gate, with a check that it is still shared. These signs were observed in Chrome 159 on
macOS 27 with one monitor.

`MeetingVideoBrowserTabSelector` finds a shared tab. Chrome puts a bar 56 points high above every page: with two buttons of
one class above the shared tab and the call, and with more above any other tab. Other bars can look the same, so a bar
counts only when the window of Chrome where a tab is chosen has closed within the last two seconds, or when the call got its
bar in that time. That window is known by the classes of its switch and buttons. It must open over a call page without
such a bar. The windows are read when a new one appears and from the choice to the end of the sharing, also while the call
is not shown. The tab found first stays the only one until another choice. When the user moves the sharing to another tab
with the button in the bar, or opens a site that replaces the page element, the video returns to the call page. The address
of the tab is never read, and the title of a window only tells two windows with one frame apart. The pictures pass the same
gate, with a check that the same element still has the bar. A failed or incomplete reading is no answer.

The source plugs into the same capture loop, mailbox and writer. Each window, display, pause or
failure closes one ScreenCaptureKit stream and opens another, and events of an earlier stream
are ignored. `verify` throws `waiting` until the current stream has a picture. The movie keeps
the last admitted picture meanwhile, and `restart` gives it the first one of the new stream. The
times given to the loop always rise, so a picture taken just before a restart is not lost. One
file therefore holds several windows and displays. A minimized window keeps its last picture. A failed
stream is tried again after 2, 4, 8 and at most 60 seconds. Stopping screen recording in macOS
ends the video. Otherwise it ends with the recording, not with the call: the next call goes into
the same file.

Pause closes the stream synchronously, before the coordinator pauses the sound. Pictures with
a time before the resume are refused, also when the pause is shorter than one check of the loop.
The automatic video continues after a pause because its consent covers the meeting. A
source chosen by hand ends at a pause.

Stop closes video input before joining audio. A meeting then waits at most ten
seconds for its video file, so a stuck encoder or disk cannot hold the sound and the text.

The last accepted image can be repeated once a second. The stream has a queue depth of three and the encoder
receives only the newest queued image. Explicit screen sources use up to 10 fps
at 720p or 15 fps at 1080p. The call-window prompt uses up to five fps.
The automatic call window is always fitted into 1920 x 1080 at up to five fps and
200 kbit/s, with a key frame at least every 20 seconds. Its stream has a queue depth of eight.
The quality setting does not apply to it.

For a transcribed recording, `tracks/window.mov` is a fragmented HEVC movie without sound.
`tracks/window.json` version 1 maps the first frame to `startSeconds` on the
meeting's monotonic clock. `endSeconds` is the exclusive end. The first-frame
marker has status `recording` and no end. If the app exits unexpectedly the local
player uses only readable fragments of a settled meeting, marks them interrupted
and does not repair a live writer. Only a successful finish records `completed`.
The existing player inserts the available video ranges into the audio composition,
skipping the same gaps as the soundtrack. Invalid or absent video leaves audio
playable. This operation does not add a video track to the audio file or its export.

## Ownership and failure boundaries

```mermaid
flowchart LR
    A[Native source] --> P[Mute and privacy admission]
    P --> W[Bounded PCM writer]
    W --> C[One compressed file with its own recovery marks]
    C --> J[Coalescing journal worker]
    J --> I[Per-chunk recovery records and index]
    W --> T[Bounded optional transcription intake]
    T --> R[Protected text delivery]
    R --> S[Coalesced session persistence]
    R --> V[Coalesced live projection]
    I --> Q[Saved-audio processing after Stop]
```

The sound of a recording is one compressed file, `tracks/recording.mp4`, written that way
from the first second; [The recording file](recording-format.md) describes it. The existing
writer orders producers and measured clocks. Only the bounded recovery capsule is written
at a chunk boundary, into the same file. Growing track JSON, hashing, full sync, journal writes and
indexing run outside the PCM queue. The journal retains one active snapshot and
one coalesced successor. A complete compatibility manifest is written at Stop.

Each capsule contains the track identity, frame extent, measured clock and
relevant capture eras. It contains no transcript, model weights or credentials.
A chunk takes its number only once it holds sound. Numbers only have to rise: a missing
one never makes the rest of a track impossible to save or recover.
If something that is not a recording has the file's name, it is left alone and every chunk
gets an uncompressed CAF of its own, as recordings before 0.9.3 have.
The per-chunk journal and the capsule provide independent recovery paths. Recovery
confines paths, rejects symlinks, verifies format/frame count and hashes the actual
sound on the disk before publishing it as a ready asset. A metadata or verification failure
preserves the partial for a later attempt.

Metadata receipts control live transcription admission. They do not hold PCM
queue reservations. Pending live offers retain their original order behind an
era receipt and have explicit count/byte limits. If that optional budget is
exhausted, release it, defer transcription and keep writing audio.

With retained streaming audio, echo admission, timestamp projection and PCM
controller commands run off the UI executor. Protected text enters a bounded
ordered mailbox. The model does not wait for a snapshot save or for the full
reading-history projection. A single persistence owner saves the latest
snapshot, and at most one live projection is active. A save rewrites the whole
meeting, so new words share one write per five seconds: a crash can lose that much
live text, never audio, and Retry after recovery transcribes the saved audio. Status changes,
edits, a changed completeness claim and Stop still store the newest words at once. A window that only
acknowledges source time queues no save, and no projection unless one is already
pending: then it adds at most one coalesced pass. Preview updates are
coalesced and yield to canonical checkpoints. If the text mailbox saturates,
it drains the accepted checkpoints and defers the remaining inference. The PCM
files are still authoritative.

Every track reports its level four times a second for the whole recording. A
plain level tick changes only `MeetingSessionCoordinator.trackLevels`, which the
level bars observe through `MeetingTrackLevel`; the meeting takes one tick per
five seconds. The app window follows `changesOutsideLiveText`, so words in
progress redraw the meeting page and captions but no other page. Status, detail,
loss and state changes reach everything at once. FluidVoice publishes each tick to
the whole window, which kept a core busy for the length of a meeting. A new view of
the level reads `trackLevels`, and a view that shows time keeps its own clock.

## Observable outcomes

| Failure | Capture | Transcript and recovery |
| --- | --- | --- |
| Recognizer preparation or inference fails, at the start or later | Continue when the recording keeps a file, on macOS and iOS alike. Without a file no other copy of the audio exists: the start fails with the error and leaves nothing running, or the recording ends | Mark deferred. Join the live owner and process finalized saved audio after Stop for retained streaming |
| Metadata/index unavailable or slow | Continue | Keep audio and conservative in-memory provenance; retry metadata |
| PCM queue temporarily saturated | Accept later valid audio | Record dropped-input health and measured gaps; never claim complete coverage |
| A packet has an unproven timestamp or a non-finite sample, or the microphone handoff is momentarily full | Drop that packet (and its pending predecessor only when a backwards stamp leaves that predecessor's end unproven); the next accepted packet starts a new clock epoch after an explicit gap. Stop or downgrade the producer only after more than 2 s of audio without a published packet, or after 2 s in which no clock interval was plausible | Mark live coverage incomplete for each loss episode and count the loss as dropped input of the track, because the saved audio lacks those packets too: no later pass or retry may call the transcript complete. A loss of a microphone candidate whose audio still waits behind its commit gate is counted only when that candidate commits, so a discarded candidate leaves no count for its successor; mute admission still uses each packet's own measured interval, which ends at its delivery at the latest |
| The privacy gate drops audio of an admitted microphone: a stamp more than one quarantine period ahead of its delivery, a full quota or invalid PCM | Continue with the next valid packet | Count each run of losses once as dropped input of the track and mark coverage incomplete, even if a microphone candidate lost it that is discarded later. Audio that a mute keeps out is not a loss |
| Optional live queue saturated | Continue | Discard only optional copies; defer recognition |
| Streaming recognizer falls behind its budget | Continue | Shed a counted interval of live audio, resume at half the budget, record it as a measured gap and mark live coverage incomplete; defer recognition only if one episode exceeds the shed bound. With retained files Stop processes the saved audio once |
| Replacing the stream after an output route or default microphone change fails with a transient error | Hand the stopped stream to the rebuild loop, which re-elects the microphone on every attempt, and report the source lost; a non-transient error or a stream that may still run ends the recording | Settle the route again after the rebuild commits; the committed microphone replaces the failed candidate's capture era |
| The selected meeting app quits or relaunches, or several copies of it run | Continue the recording. Report the source lost and keep rebuilding the stream with backoff until one copy can be captured again; only the user's Stop ends the recording. Pichi does not take the parent's stop-and-transcribe when the app closes (FluidVoice #1363, owner's decision of 2026-12-11) | Nothing is transcribed early; once the stream is rebuilt the same recording continues |
| On iPhone or iPad a call, Siri, an alarm, an audio-services reset or a changed audio device silences the microphone | Pause: close admission, finalize the chunk and show the pause on the recording screen and Live Activity. Restart the same microphone when the interruption ends, when the app is opened again, or right after the change, with about eight seconds of bounded retries; the next samples start a new chunk and writer epoch at their own host time. End the recording only when a restart definitely due in the foreground keeps failing; a background app keeps waiting. Stop during a pause succeeds. Voice enrollment needs one uninterrupted sample and still ends. A memory-only recording without streaming recognition also ends: its only audio owner cannot take a jump in time | The recording continues as one session with its gap. After a final failure transcribe the captured audio without waiting for Retry and say that the recording stopped, not that transcription was interrupted |
| On iPhone or iPad the microphone sends nothing for a moment without any system notification | Keep recording: the next packet starts a new chunk and writer epoch at its own host time, and the epoch boundary stores the measured size of the hole. A clock that moved back is not a hole | Log the size. From 0.5 s mark live coverage incomplete once and count one dropped input of the track, so no later pass may call the transcript complete; a shorter hole keeps only its measured boundary |
| Index and sidecar lost | Preserve the recording file | Recover clock/frame facts from the marks inside it |
| The app is killed while it records | The file keeps everything up to its last fragment: about the last two seconds can be missing, also when the power goes | The recovery scan of the next launch cuts off a torn end, takes the open chunk into the recording and finishes the file: the chunk's intent inside the file gives its place on the clock, the file its length. No other read does this, because the file of a running recording looks the same. A missing number before it is counted as lost input. The recording is then offered as interrupted, like any other cut one |
| A numbered chunk of a track is missing | Not applicable | Open and recover every other file under its own name, count the missing one as lost input and never claim complete coverage |
| User stops | Join capture and close files before waiting for retained live transcript saves | Healthy live mode finalizes without replay. Retained streaming that was deferred or shed an interval tries saved audio once. If recovery fails, keep the protected partial and offer retry |
| A new recording starts while an earlier meeting is transcribed | Start as soon as the earlier capture is closed and the microphone is handed back; transcription never holds the microphone. Refuse only when the earlier audio cannot be transcribed again (no saved files) | Put the transcription aside with its saved audio and steps, show it as waiting, and continue it without a request after the new meeting is processed. Title and notes edits are written at once, not with the result. A continued transcription that fails keeps its audio until the person deals with that meeting; starting another recording is not an answer to a failure nobody saw. On iPhone and iPad a failed meeting, the one just stopped included, frees the queue at once; the Mac page shows the failure first and frees it when it is left. The queue lives in memory: after a relaunch the meeting offers Retry |

### Recordings before 0.9.3 are kept compact

They have an uncompressed file for every minute of each source, which `MeetingAudioCompaction` replaces.
Recordings in one file have nothing to replace. Uncompressed sound takes 230 MB an hour on iPhone and iPad, and about 1.8 GB on the Mac, where a
call has a stereo and a mono track at 48 kHz. Where a recording carries
`retention.compactsAudio`, once its transcript is complete, or a day after its end when it
is not, `MeetingAudioCompaction` keeps each file as AAC at 48 kbit/s per channel, about 23 MB an
hour, or about 65 MB for a call on the Mac. The Mac also compacts its earlier recordings; on iPhone
and iPad a recording without the mark stays as it was captured.
Their capture and first transcription never saw compressed sound.

- One file at a time: encode beside the capture, read the copy back, compare its length and
  every second of its sound with the capture, sync, rename. Then write the per-chunk record, then the
  recording. The capture is deleted last, so a stop at any point leaves at least one whole
  file for every minute. A file that fails the comparison stays uncompressed.
- The chunk keeps the identity of its capture (path, size, SHA-256, frames), with that asset
  marked `evicted`, and names the copy in `playbackArchiveAsset`. Saved results and
  checkpoints therefore stay valid. Read sound through `storedRelativeFilePath`,
  `fileURL(relativeTo:)` or `MeetingAnalysisSpan.storedFile`, never through the capture path.
- It works only while nothing records or transcribes, rests longer than it works, because
  iPadOS ends a background app whose thread is busy for 9 of 15 seconds, and gives way to a
  start at once. It takes no mutation gate, which would make a start fail.
- On the Mac it waits for the charger and for a cool machine. Afterwards the file system compresses
  the recognition results (`MeetingResultFileCompression`): same bytes, size and hash for every reader.
- When saving a completed, failed or interrupted recording with retained audio, the store checks
  the persisted owner and audio deletion marker, including for AAC and edits without chunks.
  Late edits preserve the dismissal of the same recovery offer even while the sound is kept.
  Retry starts a new attempt. Older CAF snapshots also inherit verified compact locations.
  Live capture checkpoints skip this lookup.
- Use `create` before capture. A first `save` of a completed recording is also supported after
  the writer has placed its sound in the session directory. That save verifies the referenced
  files, including negative frame positions within a shared MP4 track's lead-in. A snapshot naming
  missing sound cannot recreate a deleted recording. Capture interrupted before its first chunk
  can save an empty initial checkpoint without a prior manifest.
- An admitted Retry holds the sound while it waits for the audio lease. The "After transcription"
  policy keeps audio when coverage is known to be incomplete. On older records without an explicit
  result, a gap or an incomplete coverage event is enough. Dated policies still expire those
  recordings on schedule.
- A player or an export holds a `MeetingAudioReading`; captures are not deleted meanwhile.
  Deleting a recording or its sound joins the work first.

The first launch of a new app version also empties the system's cache of compiled models
(`MobileCompiledModelCache`). iOS adds about 200 MB there for every installed version and
removes nothing; the models in use are prepared again for a new version in any case.

The writer bounds both PCM bytes and duration. It never substitutes an unlimited
queue for reliability. If the OS supplies no samples, storage cannot accept bytes,
power is lost or a process is killed, software cannot manufacture missing audio.
Keep explicit evidence of such gaps and preserve all available files. Continuing
the recording must not be confused with claiming every source frame was saved.

Mute/privacy admission remains before persistence. A strict no-file policy never
silently falls back to unencrypted files. Deferred publication remains closed if
its required privacy processing fails.

## Verification

Use the actual integration target with deterministic substitutes at model and I/O
boundaries. Tests must cover delayed/failing metadata, consumer rejection, bounded
queue overflow and later recovery, preservation of earlier PCM after a bad buffer,
automatic recovery at Stop, cancellation, and reconstruction without an index.
The retained streaming regression holds text delivery while the real
transport processes more than 60 seconds of PCM per source. A separate gated
store test holds a transcript save while later words arrive and capture closes.
Long synthetic capture must decode and compare saved PCM, keep the actual native
clock cadence, and avoid a mandatory per-minute finalization barrier.

Source review, synthetic long-call tests, actual inference, native capture and a
physical conference are separate evidence. Installation uses the frozen signed
candidate and the existing [native acceptance](agent-workflow.md#native-acceptance)
and [Mac distribution](macos-distribution.md) procedures.
