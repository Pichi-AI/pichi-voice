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
| The disk refuses writes | Up to 2 MB of compressed sound, about two minutes of a call, wait in memory and are written in order when it accepts them again. A chunk is ready only when its packets are read back from the disk. The user is told at the first refusal. If the disk still refuses at Stop, the last chunk is shortened to what the disk has and counted as lost input, so the transcript is never called complete |
| The file cannot take a source any more | That source goes on in uncompressed CAF files of its own, one per chunk, beginning with the sound that was refused |
| The recording goes on in a finished file | The header is opened and synced before the index is cut off; a new index is written at the next end. The origin stays. A header that says finished without a whole index behind it counts as unfinished and is repaired |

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
