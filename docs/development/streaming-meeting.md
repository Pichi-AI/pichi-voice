# Streaming meeting processing

New meetings use continuous recognition and speaker processing for both in-room and online-call
capture. This is a meeting policy, independent of the selected speech model or a legacy stored
processing preference. Backend admission validates the selected model, language and source
topology before capture; unsupported requests never silently become after-recording jobs.
Recognition, text privacy and speaker attribution share the existing meeting pipeline,
resource owners, session store and native capture engines.

Every model offered for meetings must register the same live input contract: bounded microphone
and multi-track PCM, progressive ASR observations and continuous speaker processing. Provider
adapters own language, artifact and inference differences. New providers must not introduce a
separate capture loop, caption-only model substitution or a hidden full-recording pass at Stop.
Explicit retained-file retries continue to use the saved recording's processing recipe.
The one exception is a recipe that can never run: a language the saved model does not declare,
or a speaker mode it does not support. Such a retry moves to a registered model that can
process the recording. A dictation-only selection is replaced before capture, never inside it.

## Recordings without speaker labels

The Mac records every meeting with speaker labels. No page there turns them off, so a stored "off"
has no effect: nobody could see it or turn it back on. iPhone and iPad clear such a value at launch.
A recording that was saved without labels gets them when it is processed again, and its page offers
that while the audio is kept. The session says that it has labels only once the new transcript is
saved; a failed or cancelled run keeps the stored transcript and its state.

Speaker separation is still an optional participant of this pipeline. A new recording with labels off
streams too, when the selected model, language and source topology can stream on this Mac, iPhone
or iPad; otherwise it keeps recognition after Stop. The same capture, transport, ASR windows,
privacy admission and Stop sequence run. In place of the diarizer, one session accepts every
sample at once, reports the processed watermark equal to the accepted samples and no voices, so
no word waits for attribution and no identity is created. No speaker model or voice encoder is
located, validated, downloaded or loaded, and idle preparation keeps only the speech model ready.
The attempt's identity keeps its own transcript-only speaker fingerprint. Sessions saved before
this behavior stored no mode and still decode, retry and resume as `afterRecording`.

Required-resource setup on iPhone and iPad checks and downloads speaker models only while
speaker labels are on.

The first attempt is pinned to the recording model. A later attempt of a recording with labels keeps
that model. One that adds labels to a recording saved without them follows the current selection: it
recognizes the speech anew, and the exact files of the recording may be gone. One that still runs
without them, including recovery after an interruption, follows the current selection when that
selection can stream, and otherwise keeps the recording model too. No choice blocks a retry in a
language the chosen model lacks: the replacement rule above applies to these recordings too.

## Why continuous speaker state

Nemotron uses an arrival-order speaker cache and a recent-frame FIFO. Resetting its state for
each ASR phrase loses the meaning of speaker slots. One attempt therefore owns one diarizer
state from the first sample through the final right-context flush. Speaker slots identify
anonymous voices within this attempt; they do not establish people's names or the owner's
identity.

The registered streaming profile is the pinned FP16 fast128 Core ML artifact with CPU-only
execution. On the physical A10X iPad, isolated diarization of 180 seconds took 46.6 seconds
with a sampled application footprint peak of 243 MiB. These are model-only measurements;
they do not establish joint ASR/privacy throughput, attribution quality or battery cost.
The fast128 input-buffer latency is 10.56 seconds before inference time. Its throughput is
more suitable for the old iPad than the measured fast32 variants, at the cost of later labels.

Sources: [NVIDIA model card](https://huggingface.co/nvidia/Nemotron-3-Diarization),
[Core ML conversion](https://huggingface.co/FluidInference/nemotron-3-diarization-coreml),
[diart incremental, overlap-aware alternative](https://github.com/juanmc2005/diart).

## Processing and publication

```mermaid
flowchart TD
    PCM[Native mono 16 kHz capture] --> Queue[Bounded PCM transport]
    PCM -->|Only when audio saving is enabled| Files[Existing audio writer]
    Queue --> Worker[One prepared inference worker]
    Worker --> Diarizer[Persistent speaker cache and FIFO]
    Worker --> ASR[Bounded progressive ASR windows]
    ASR --> Privacy[Existing contextual privacy admission]
    Diarizer --> Tail[Protected word attribution tail]
    Privacy --> Tail
    Tail --> Store[Session checkpoints and live presentation]
    Tail -->|Acknowledged acoustic retention floor| Diarizer
```

* Capture uses one monotonic sample clock. Native word timestamps retain their original
  values and identities. An ASR window identity differs from the continuous speaker epoch.
  Transient previews, including privacy-approved and attribution-held words, use those
  native bounds until source-clock projection. Rounded presentation timestamps can lie
  outside admitted PCM at a pause and must not feed the source timeline.
* The logical stages run concurrently with capture, while expensive inference operations
  run cooperatively in sequence. Two independent tasks must not compete for model residency.
* A prepared ASR session and one diarizer remain inside their original resource scopes.
  The command controller joins both scopes on success, failure and cancellation.
* PCM windows are at most 20 seconds. Each source has its own transport, which charges
  that source's queued and in-flight audio against its own 60-second budget. There is no
  complete AAC archive in streaming mode.
* Acoustic processing progress does not prove that ASR recognized the same prefix. The
  adapter reports an explicit ASR stability cursor, including sealed silence windows.
* Privacy admission precedes display and persistence. The existing lexical tail can span
  ASR windows. Previously admitted text is never sent through redaction a second time.
* Only protected words covered by both the ASR and acoustic cursors enter attribution.
  Neighbor and short-interruption rules reuse the canonical policy. A finite future context
  permits revisions; ambiguous evidence eventually remains explicitly uncertain.
* Speaker-only patches apply to the latest stored segment. They preserve current text,
  native timing, privacy status and completeness. Session speaker aliases remain session data.
* Native callbacks can publish safe metadata and checkpoints but cannot recursively submit
  commands to their own worker. Eviction is acknowledged after publication, outside callbacks.

The protected pending queue and attribution tail have independent word, text-byte and
activity limits. A long pause alone is not a failure. Invalid input, unsupported native
timings, an exceeded word, text-byte or activity limit, a failed recognizer and an
exhausted shed bound stop the attempt explicitly and preserve completed protected text.
A full audio budget is not one of them: the source sheds a counted and reported interval,
as described next. No frame is dropped without that report, and there is no hidden
full-audio fallback.

A source that cannot keep up is different: its transport budget or its two-second capture
intake is full, but nothing is broken. That source sheds live audio instead of stopping
the attempt:

* The capture callback never waits and the writer already owns the audio, so the retained
  recording is untouched. Only live recognition of the shed interval is lost.
* The open ASR window is sealed when shedding starts. Admission resumes when the backlog
  has drained to half the budget, and the first admitted packet starts a new measured
  span, exactly as the first packet after a mute. Words and VAD queries cannot cross it.
* Source activity does not see shed packets, on the desktop capture tee and in the iOS
  microphone runtime alike, so no pending speech waits for text that live recognition
  will not produce.
* Each episode is logged once with its frames and audio duration (`overload
  state=shedding`, then `state=recovered` or `state=ended` with `shedFrames` and `shedMs`).
* The session takes the existing coverage receipt (`transcriptCoverageIncomplete`) and the
  transcript is not labelled complete while the meeting lasts. Capture reports the episode
  as a `liveAudioShed` event and repeats it in the Stop receipt.
* With retained files Stop treats a shed interval like a deferred live attempt: it joins
  the live attempt, which has consumed all its admitted audio by then, and processes the
  saved audio once. A successful pass replaces the live text, covers the interval and ends
  the receipt. A failed pass keeps the live text as an interrupted result that can be
  retried. A recording without finalized audio keeps its live result, marked partial.
* Memory-only streaming has no archive, so there the shed interval stays untranscribed
  and the receipt is its only record. Non-streaming strict capture is different: its
  archived consumer keeps the audio in RAM and replays the complete recording after Stop,
  so its result has no missing interval.
* The other source keeps running. Echo admission treats each source independently and
  counts late evidence, so a shed on one source does not disable the other.
* Echo suppression is unavailable for microphone words that fall inside the shed interval
  of the application source. That interval has no application words, so the comparison
  finds nothing to match, the verdict is "not echo", and such words are published as the
  local user's. The same already holds for application words that arrive later than the
  60-second echo history: they are counted as late evidence and no longer revise
  microphone words. The incomplete-coverage receipt covers both cases, and the pass over
  saved audio after Stop scores echo with both sources complete.

Invalid PCM, a changed format, a cancelled attempt and a failed recognizer stay terminal.
So does one episode that sheds more than 300 seconds of audio: with a 60-second budget
and a 30-second resume mark, a worker that could not finish 30 seconds of audio in that
time ran slower than a tenth of real time or made no progress.

With retained streaming audio each processed window reaches the session owner through the
protected text delivery described in [Recording reliability](recording-reliability.md).
The cost of a window there follows what it changed, not the length of the meeting:

* A window that adds or changes no stored segment, speaker revision, echo revision,
  track, speaker or completeness only acknowledges source time. It leaves the session and
  its change stamp alone, queues no whole-session write, rebuilds no segment index and
  does not rebuild or republish the reading history. A changed preview still replaces the
  previous partial of the same source.
* Such a window is acknowledged at once only when no history projection is running or
  owed. Behind a pending projection it waits for the words shown before it: it costs at
  most one more coalesced projection pass, and its acknowledgement follows that pass.
* A window with content merges into the session, hands the latest snapshot to the single
  persistence owner and schedules the coalesced history projection, as before.
* Skipping the write of a silent window loses nothing that is protected. Its
  acknowledgement only releases pending speech evidence, the words of that source time
  were handed to the persistence owner by the window that carried them, and the PCM
  files stay authoritative.

Memory-only streaming keeps its awaited checkpoint: every window there still waits for
the store and for the history projection.

The support log of a production build keeps one line per window, not one per progress step:

* While a streaming scope is active, a utility task keeps one trivial hop to the main actor
  outstanding and checks on it twice a second. A hop that waits more than two seconds logs
  `main_actor_stall state=began` once and `state=ended durationMs=...` when it is served.
  No stack is captured. Live recognition still enters the main actor for every window, so
  a stall there delays recognition even though text delivery no longer waits for storage.
* `phase=progress` lines and the begin and end lines of the spans that the streaming
  worker repeats for every window (`asr.infer`, `voice.encode`) are verbose diagnostics.
  Debug builds and builds with `FLUIDVOICE_DIAGNOSTICS` still write them, so tooling that
  reads them needs such a build. The same spans in file processing, a retry or enrollment
  run outside the streaming worker and stay in the support log, as do `nemotron.diarize`
  and every one-off span. Window, finish, stop, overload and state lines are unchanged.

## Capture admission and interface work

The capture owner freezes the request and completes required installation, permission and
audio-session checks. Native model loading then belongs to the processing attempt, rather
than a throwaway ASR warm-up before microphone activation. Streaming preparation begins
when the first progressive PCM window arrives. The existing bounded transport holds initial
samples during preparation; it does not add a second audio queue. Both PCM modes prepare
their pinned privacy capability before publishing recognized text. Cancellation joins native
preparation even when the underlying load cannot stop cooperatively. Hardware activation
and first-time permission prompts still have real latency.

Protected transcript history is separate from the bounded acoustic and privacy working tails.
The interface can retain every approved word while model context stays bounded. Reading
projection and paragraph composition run outside MainActor, with generation checks before
publication. Lazy lists render visible paragraphs. Health-level changes do not invalidate
saved transcript reading caches. Manual scrolling pauses automatic following until the user
returns to the bottom or explicitly requests the latest text.

Speech redaction applies to recognized transcript content, including correction text and
external identity suggestions. Explicit participant aliases, meeting titles and input display
metadata remain user data. Renaming a participant or title does not change transcript bytes
or rerun NER over the meeting. Transcript edits and speech publication keep their privacy
admission; metadata exemption does not authorize publishing new unprotected words.

## Stop, retained audio and compatibility

Normal Stop joins native capture, queued inference, the diarizer's final context and the
privacy/attribution tail. It does not repeat diarization over the whole recording. The session
coordinator merges the final checkpoint before creating the processing result.

Audio saving remains an independent capture setting. When enabled, the existing writer
receives the same capture alongside the bounded consumer. A later retained-file retry uses
the pinned recording mode and profile. When disabled, audio remains in bounded memory and
cannot be recovered after process termination.

Missing mode fields in old serialized sessions still decode as `afterRecording`. The new
meeting default does not reinterpret saved sessions or checkpoints. Legacy configuration
identities remain unchanged; streaming identities include the mode and exact model profile. An
unsupported backend or source topology is rejected before permissions and preparation.
Online calls use the registered bounded multi-track input with one shared inference owner.

## Enrolled owner identity

An attempt freezes the existing enrolled reference and collects bounded, disjoint clean
voice excerpts alongside the continuous speaker state. Verification runs after the acoustic
worker closes its ASR and diarizer scopes. It is a final identity refinement, not a live claim
that an anonymous slot belongs to the owner. Only an accepted comparison marks an existing
participant as the local user. Protected words, native timing, stable IDs and explicit aliases
remain unchanged. Missing, insufficient, ambiguous or inconsistent voice evidence retains an
ordinary participant label.

Enrollment, encoder installation and the private profile store use the existing service
operations. Streaming never enrolls a meeting voice automatically or downloads an optional
encoder before admitting capture. The composite attempt identity includes the evidence
policy. Exact older anonymous streaming recipes remain resumable with owner verification
disabled, even if a profile has since been enrolled. See the owner-identity contract in
[mobile meetings](mobile-meetings.md#streaming-owner-voice-identity).

## Continuing participant reading convention

The displayed transcript assigns a short mixed insertion to the continuing main participant.
For `A / mixed / B / mixed / A`, the complete bounded insertion reads as A. The closest clean
participant before the interruption owns the pending bout; an older participant cannot claim
it merely by appearing inside the insertion. A clean `A / B / A` exchange remains three turns.
At a genuine change of participant, an unresolved short prefix can still follow the incoming
participant under the existing neighbor rule. Missing audio, manual corrections, incompatible
tracks or speaker epochs, temporal conflicts and long insertions block inference.

This is a reading convention, not source separation or proof of who spoke each recognized word.
Labels show plain participant names. They do not show multiple-speaker, interrupting or
estimated annotations. An unresolved passage without defensible context retains the ordinary
unknown-participant label. Word times, raw candidate voices and overlap evidence remain intact
in the canonical JSON. A shared batch projection supplies history, live captions, desktop,
text export, CLI labels and summary citations. Reading an archive never rewrites its manifest.

New attempts freeze `enableMainSpeakerContinuation` in their attribution policy. Missing keys
decode to false, preserving old checkpoint identities and processing on resume. The current
reading projection can apply the convention to old archives independently of their raw evidence.
Legacy inferred identities cannot act as independent anchors for another contextual guess.

## Verification boundaries

Model-free contract tests cover PCM continuity, explicit stability cursors, privacy boundary
holds, bounded protected history, long silence, late speaker revisions and joined native
cleanup. The opt-in mobile E2E test separately measures paced joint inference, pre-Stop safe
publication, native word preservation, no-audio-file behavior, resource samples and Stop tail.
Detailed profiling is explicitly gated and records scalar timing/resource metadata.
The paced diagnostic also records configuration admission, synthetic capture-command latency
and bounded MainActor queue-entry samples, separated from utility continuation delays and
sampling gaps. Phase aggregates separate capture, Stop and metadata saves from the test's
own synchronous artifact checks after completion. Queue-entry samples measure scheduler
availability, not physical touch latency or rendered frame rate. Startup diagnostics distinguish command
admission, capture request and capture return without recording speech or participant names.

Short recordings need not emit a complete protected word before Stop. Longer paced tests
must observe protected canonical output during capture and final cursor convergence. Silence
tests include long empty intervals and a returning voice, and are scored separately for
hallucinated text, participant continuity and identity verification. A successful test runner
exit alone does not establish any of those quality measures.

Automatic Fathom annotations are a weak comparison reference, not manually verified DER
ground truth. One ASR stream also cannot reliably recover both word sequences in overlapping
speech. Contextual reading ownership remains an evidence-gated heuristic rather than source
separation or proof of the words spoken by each voice.
