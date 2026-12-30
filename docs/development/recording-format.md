# The recording file

A recording's sound is one file, `tracks/recording.mp4`, written compressed from the first second. It is an
ordinary MP4: QuickTime, browsers and ffmpeg open it, and it can be copied, sent or moved as it is. Nothing is
encoded a second time later, and there is no uncompressed copy. Chosen by the owner on 25 December 2026.

FluidVoice stores a minute per file and source as uncompressed CAF. Pichi keeps its writer, which owns order,
measured time, gaps and privacy, and replaces only the sink behind it (`MeetingAudioChunkSink`).

## Optional window video on macOS

A local screen movie with no microphone or an explicitly imported MOV is a completed
`MeetingSession` with `isScreenRecording == true`. The profile store commits the manifest
and self-contained `tracks/window.mov` together. The movie may include computer sound.
It has no separate audio tracks in the manifest and no `window.json`. Audio retention
and Delete Audio never mark this sound as removed. Delete the whole recording to
remove the movie. Download copies the original bytes. Import leaves the source alone.

For meetings and room recordings with a microphone, the separate silent
`tracks/window.mov` counts toward the current profile's video limit, including an interrupted
movie. `tracks/window.json` version 1 gives the status and the first and last times on the meeting clock.
The automatic call window writes the same two files. Its movie can show several windows of the call one
after another on one 1920 x 1080 canvas, and the last picture during a pause.
Automatic audio retention preserves both files. Download uses the meeting mix while sound
is available. After audio deletion, download checks that the staged file has one video
track and no sound before it is delivered. Full meeting deletion removes the directory.
Manual video cleanup lists completed videos older than seven days, oldest first. The user selects the files
and confirms the count and size. Only the selected unchanged files of completed, unprotected meetings with
complete transcripts can go. Hold `MeetingAudioReading(session.id)` while playing, exporting or sharing.

Freeze `profile` from `PrivateProfileStorage.current` at admission and read `SettingsStore.shared.meetingVideoQuality`
once. Before opening the movie and every five seconds on the video task, call
`let status = await MeetingVideoStorage.shared.check(session: session, directory: sessionDirectory, profile: profile)`.
Warn on `.nearLimit`. When `!status.allowsVideo`, decline or finish just the video. Audio and transcription have
their own admission and lifetime. The budget keeps the existing two-source audio reserve plus 1 MB for video
fragments. File size checks are periodic, so an encoder burst can cross the selected limit.

### Sizing evidence, 26 December 2026

The HEVC writer from `9a6f9e330` (`scripts/diag/video.swift`, class `Track`) encoded 1920 x 1080 synthetic NV12
frames at 5 fps, with a ten-second fragment interval and no audio. Each input lasted 60 seconds. The slides had
a heading, twelve text rows and bars, with a new slide every ten seconds. Motion used FFmpeg `testsrc2`.
Each of the four MOV files decoded to 300 frames at 5 fps in ffprobe. Only the one-minute bytes were measured.
The remaining columns extrapolate linearly in decimal MB. Each pair gives **video / video plus Mac audio**,
using the approximate 65 MB per hour for sound below. Transcript, index and working space are additional.

| Input | Resolution and target | Bytes in 60 s | 30 min | 60 min | 90 min |
| --- | --- | ---: | ---: | ---: | ---: |
| Slides | 720p, 170 kbit/s | 393,992 | 11.82 / 44.32 | 23.64 / 88.64 | 35.46 / 132.96 |
| Motion | 720p, 170 kbit/s | 1,301,715 | 39.05 / 71.55 | 78.10 / 143.10 | 117.15 / 214.65 |
| Slides | 1080p, 400 kbit/s | 583,083 | 17.49 / 49.99 | 34.98 / 99.98 | 52.48 / 149.98 |
| Motion | 1080p, 400 kbit/s | 3,041,898 | 91.26 / 123.76 | 182.51 / 247.51 | 273.77 / 371.27 |

The macOS writer from `3cfbaccf1` (`MeetingWindowMovieWriter`) also encoded both inputs, this time with
the frames scaled to the preset resolution before encoding. It uses a one-second keyframe interval and
two-second fragments after the first second. All four MOV files again decoded to 300 frames in 60 seconds.
This exercises the writer directly, without screen access, throttling of still windows or an audio device.
The same extrapolation gives the following estimates in MB.

| Input | Resolution and target | Bytes in 60 s | 30 min | 60 min | 90 min |
| --- | --- | ---: | ---: | ---: | ---: |
| Slides | 720p, 170 kbit/s | 2,619,526 | 78.59 / 111.09 | 157.17 / 222.17 | 235.76 / 333.26 |
| Motion | 720p, 170 kbit/s | 1,431,042 | 42.93 / 75.43 | 85.86 / 150.86 | 128.79 / 226.29 |
| Slides | 1080p, 400 kbit/s | 4,075,418 | 122.26 / 154.76 | 244.53 / 309.53 | 366.79 / 464.29 |
| Motion | 1080p, 400 kbit/s | 3,340,591 | 100.22 / 132.72 | 200.44 / 265.44 | 300.65 / 398.15 |

For the 720p slides, ffprobe counted six keyframes totaling 282,565 bytes in the probe and sixty totaling
2,518,846 bytes in the macOS writer. Keyframes account for 96% of the latter file. The two writers also
differ in scaling and fragmentation, so this comparison cannot isolate the effect of one setting.

At the nominal rates one hour of video is 76.5 or 180 MB. At the measured rates of the macOS writer, 100
one-hour 720p videos would take 8.59 GB for motion or 15.72 GB for slides. Including audio brings those
estimates to 15.09 and 22.22 GB. The defaults are 720p and a 10 GB video budget. Duration, motion, encoder
behavior and audio activity determine how many meetings fit.

## Layout

```mermaid
flowchart LR
    subgraph recording [While recording]
        A[ftyp] --> B[16 reserved bytes] --> C[moov: the tracks] --> D[mark] --> E[about 1 s of one source] --> F[about 1 s of the other] --> G[...]
    end
    subgraph finished [Finished]
        H[ftyp] --> I[mdat: the same bytes, untouched] --> J[moov: index]
    end
    recording --> finished
```

- While recording the file is a fragmented MP4. Each fragment (`moof` + `mdat`) holds about a second of one
  source and stands alone, so everything before the last one stays readable whatever happens next.
- At the end an index is appended and synced, then the 16 reserved bytes become the header of one `mdat` over
  everything before it, and the file is synced again. The file is a valid recording before, between and after
  the two writes.
- One AAC-LC track per source: 1 is the system audio, 2 the microphone. 48 kbit/s per channel on average,
  silence costs almost nothing. A call on the Mac takes about 65 MB an hour, a recording on iPhone or iPad
  about 23 MB.
- `MeetingRecordingContainer` knows the bytes, `MeetingRecordingStream` writes them, `MeetingRecordingReader`
  reads a range of frames as `AVAudioFile` reads a file.

`AVAssetWriter` was tried first and refused, measured on macOS 26: it closes up a gap in a source, so the
sources drift apart; after a hard stop 9 of 35 seconds were left when one source had been silent; and a changed
sample rate ended the track.

## Time

- Frame 0 of every track is the same moment: the first sound of the source that opened the file. Its second on
  the meeting's clock is `origin` in the marks. A source that began up to a second earlier has negative frames.
- The analysis still works in chunks of a minute with their measured clocks. A chunk is a range of frames:
  `captureAnalysisAsset` with the encoding `aacLCRecordingV1`, `recordingTrack`, `startFrame` and `frameCount`.
  Its size and SHA-256 are those of the compressed packets of that range, the same before and after the index.
- Where a chunk begins, its track is brought to the chunk's place on the clock with silence, so the sources stay
  together in any player. Within a chunk nothing is inserted; the chunk's `clockMapping` keeps the exact times.
- A track has one sample rate and channel count, those of its first sound. Later sound in another format is
  converted, and the chunk's mapping counts the stored frames.
- When a source stops and rejoins the same open file, the previous encoder's padding and the new
  encoder's priming count toward the pause. Neither belongs to the new chunk.

## Marks

`uuid` boxes with JSON lie between the fragments, where players pass over them:

| Mark | When | What it says |
| --- | --- | --- |
| `MeetingRecordingPart` | At the first sound of a chunk | Track, first frame, origin and the chunk's intent: identity, number, start time |
| `MeetingAudioRecoveryCapsule` | At its end | The whole chunk with its measured clock and capture eras |

They contain no transcript, no model weights and no credentials. The recording can be put together again from
this file alone.

## When something fails

| Event | What is left |
| --- | --- |
| The app is killed | Everything up to the last fragment: at most about two seconds are missing. The next launch checks the file, cuts off a torn end, takes the open chunk by its mark and writes the index |
| The power goes away | The disk is told to keep the sound (`F_FULLFSYNC`) about a second after each write, on a queue of its own. Every fragment carries a checksum, so an end that the disk never wrote is found and cut off |
| A damaged fragment has more sound after it | Neither recovery nor resuming may truncate the file at the damaged fragment. The original stays intact for later recovery. An unreadable section is not automatically reconstructed |
| The disk refuses writes | Up to 2 MB of compressed sound, about two minutes of a call, wait in memory and are written in order when it accepts them again. A chunk is ready only when its packets are read back from the disk. The user is told at the first refusal. If the disk still refuses at Stop, the last chunk is shortened to what the disk has and counted as lost input, so the transcript is never called complete |
| The file cannot take a source any more | That source goes on in uncompressed CAF files of its own, one per chunk, beginning with the sound that was refused |
| The recording goes on in a finished file | The header is opened and synced before the index is cut off; a new index is written at the next end. The origin stays. A header that says finished without a whole index behind it counts as unfinished and is repaired |

An open part can have a start mark but no decodable sound, or a checkpoint beyond the sound on
disk. Recovery keeps the frames that exist and records lost input in either case. A checkpoint
behind the end of the available sound does not prove any loss.

Only the recovery scan of a launch may finish a file. Any other reader leaves an unfinished one alone, because
that of a running recording looks the same.

## Reading

Read a chunk through `storedSound` or `MeetingAnalysisSpan.storedFile`, never through a path: they know both the
range in this file and the files of older recordings. `soundFile(in:)` hands out a temporary file for work that
takes only files. Recordings made before 0.9.3 keep their CAF or M4A file per minute and stay readable;
`MeetingAudioCompaction` still makes them compact and has nothing to do for new ones.

A Mac or iPhone version before 0.9.3 cannot play a recording made with this file, but any MP4 player can.

## Video playback and recovery

The audio container remains independent. The Mac saves a confirmed window to
`tracks/window.mov` with a `tracks/window.json` clock marker. The transcript player
combines them at playback time. An audio export does not include the window.
See [capture scope and recovery](recording-reliability.md#optional-window-video-on-macos).

### Keyframe comparison, 26 December 2026

A separate 720p test kept the writer from `805826cc8`, five frames per second,
a target of 170 kbit/s and a two-second movie fragment interval. Six synthetic
grayscale slides with a title, twelve rows and bars changed every ten seconds.
The encoder received 300 NV12 frames with 60 seconds of timestamps, faster than
real time. This input differs from the earlier sizing tests.

| Maximum keyframe interval | Keyframes | Final bytes |
| --- | ---: | ---: |
| 1 second | 60 | 3,934,434 |
| 2 seconds | 30 | 2,013,106 |
| 3 seconds | 20 | 1,386,521 |

The recorder uses three seconds to reduce repeated encoding of text. Seeking can
require decoding up to three seconds from an earlier keyframe. Copies made before
finalization after frames 25, 49, 100, 165, 229 and 295 decoded to 15, 45, 95,
155, 225 and 285 frames with both the one-second and three-second keyframe settings.
Both completed movies decoded to 300 frames. These samples measure one encoder
and workload. They do not establish an upper bound on data loss after a crash.

## Reading `video.mp4` on the meeting page

A meeting can hold a silent `tracks/video.mp4` with its times in `tracks/video.json`. This section covers only how
the Mac app plays, downloads and deletes these two files. When a meeting also has `tracks/window.mov`, that movie
is used, because the person chose its source. If `window.mov` is missing or empty, or `window.json` is missing or
cannot be read, `video.mp4` is used instead.

- **Place on the timeline.** `origin / timescale` in `video.json` is the host time of the first picture, in seconds.
  Subtract `MeetingAnalysisManifest.presentationOrigin(of:)` to get its place in the meeting. Interruptions
  already take up their time inside a closed `video.mp4`, so it needs one offset and no cuts of its own.
- **Pauses.** The player skips the pauses of the recording, for the picture as for the sound. Where only the video
  was interrupted, the last picture stays and the sound goes on. When `video.json` has no `end`, the last picture of
  the file stays until the sound ends.
- **Unfinished file.** After a crash the player shows the readable part. Reading never finishes or repairs the file.
  AVFoundation ignores the start time of a fragment and shows each one right after the one before it (measured on
  macOS 27 on 2026-12-29), so later pictures would come too early after every still or interrupted picture.
  `MeetingVideoPlaybackSource.pictures()` therefore places the fragments by their times in `video.json`. The recorder
  writes `end` to `video.json` before the index of `video.mp4`, so a file with an `end` can still have no index. It is
  read the same way. When its list of fragments cannot be used, it plays as it is.
- **Damaged file.** The sound plays and the page shows a message. A meeting without video looks as before.
- **Download.** The picture and the sound of the meeting go into one new file. The picture is encoded again at an even
  five pictures a second, so a change can come up to 0.2 s late. Without the even pace `AVAssetExportSession` gives
  the last picture the length of the one before it, and a window that stood still at the end disappears too early.
  `video.mp4` stays as it is.
- **Delete video.** Both files go inside `MeetingAudioReading.whileIdle`, which refuses while the meeting is being
  played or exported, or while a copy with sound is being prepared for sharing. The upload itself does not block it.
  The sound, the transcript and `window.mov` stay.
- **Deleting the audio.** `MeetingSessionStore.deleteAudioFiles` keeps only `window.mov` and `window.json`, so Delete
  Audio and audio retention remove `video.mp4` and `video.json` as well.

The video storage limit and the manual video cleanup look only at `window.mov`. Saving to Pichi does not send
`video.mp4`, and the iPhone and iPad app does not play it.
