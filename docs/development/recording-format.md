# The recording file

A recording's sound is one file, `tracks/recording.mp4`, written compressed from the first second. It is an
ordinary MP4: QuickTime, browsers and ffmpeg open it, and it can be copied, sent or moved as it is. Nothing is
encoded a second time later, and there is no uncompressed copy. Chosen by the owner on 25 December 2026.

FluidVoice stores a minute per file and source as uncompressed CAF. Pichi keeps its writer, which owns order,
measured time, gaps and privacy, and replaces only the sink behind it (`MeetingAudioChunkSink`).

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

## Video of the call window

With call video on, the Mac app writes the picture into a file of its own, `tracks/video.mp4`, and its times
into `tracks/video.json`. It is not a track of `recording.mp4`: the reader of the sound stops at the first
fragment that is not its own. The two files share no queue and no writer, so a failed video leaves the sound as
it is. `MeetingVideoFile` owns both video files and reuses the box writer of `MeetingRecordingContainer`. What
may get into the picture and when there is none is in [Privacy](../product/privacy.md#call-video-on-mac).

- One HEVC track without sound, 1920×1080, at most 5 pictures a second, about 200 kbit/s on average. A window of
  another shape is shown whole, with black edges. A still window sends no pictures, and the last one stays.
- The source can change in the middle of the file: the call window, or the screen or window the person shares while
  the call window is hidden. The file stays one, and every source is fitted into the same 1920×1080 picture.
  Pictures that still wait to be written at the change, up to half a second of them, are dropped.
- The file grows and ends like the sound's: fragments of about two seconds with a checksum for every frame, then
  an index and the `mdat` header over everything before it. It appears with the first picture, and only in a
  `tracks` folder that exists, so deleting the sound removes the video and nothing creates it again.
- While the disk refuses writes, up to 8 MB of compressed video wait in memory. After that, frames are dropped
  until the next key frame. A file that the disk does not let close is tried three more times, after 1, 2 and 4
  seconds. After that it stays as it is on the disk: without an index, but playable up to its last whole fragment.

The file's second 0 is its first picture, not the first sound. `video.json` places it on the Mac's host clock,
the clock of the sound's `origin`:

```json
{"version":1,"timescale":90000,"origin":900000000,"events":[
{"at":900000000,"frames":10,"kind":"fragment"},
{"at":900180000,"kind":"gap","reason":"paused"},
{"at":901080000,"frames":4,"kind":"fragment"},
{"at":901260000,"kind":"end"}
]}
```

`origin` and `at` are host times in units of `timescale`; `at - origin` is the place in the file. A `fragment`
gives the time of its first frame and the number of frames. A `gap` says why no pictures follow: `paused`,
`sourceUnavailable` (nothing to record, or the source has changed), `captureFailed`, `encodingFailed` or
`diskBehind`. It lasts until the next `fragment`, and a player shows the last picture meanwhile. `video.json` does
not say which source a `fragment` shows. `end` is written when the file is closed; without it the recording was cut
short.

After a crash everything up to the last whole fragment plays, even before recovery; about the last three seconds
can be missing. When the next launch offers the interrupted meeting, `MeetingVideoFile.recover` cuts off a torn
end, writes the index and repairs a torn last entry of `video.json`. It leaves alone a file that is still being
written, a finished one and one with a damaged fragment before later video.

## Sharing

The sound's file is meant to be the thing that is shared. Text, speakers and times could be added as further marks:
readers pass over marks they do not know. A part that must not leave the Mac belongs in none of them. Nothing of this
exists yet.
