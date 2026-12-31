# Meeting microphone admission on macOS

Online recordings start with microphone recording enabled. An explicit mute transition pauses microphone admission and an explicit unmute transition resumes it. The last state survives hidden controls, unavailable observations, missing permissions and snapshot timeouts. There is no checking/unknown product state. In-room recording and meeting playback retain their existing behavior.

The existing microphone icon is a button in the recording canvas and compact pill. It controls
only recording the local microphone in Pichi, without changing the conference's microphone or
the other participants' audio. A manual pause lasts for the current recording until the user
enables it here. Conference unmute and temporary PTT cannot clear a manual pause. Local enable
still respects a remembered conference mute. The indicator exposes the effective state, reason
and local action through localized help and accessibility. A new recording resets local intent.

The recording canvas warns when Pichi is recording a healthy microphone track and
call mute synchronization is enabled but unconfirmed. Binding a window alone does
not clear this warning. A readable microphone state in the bound call confirms
it even when the state has not changed. Briefly hidden controls keep this
confirmation for the existing ten-second browser heartbeat lifetime. The next
observation tick after expiry restores the warning. A confirmed call end clears
the indication immediately. These changes never grant or withdraw audio access.
The recording report still records whether the observer ever bound to a call.

## Observation paths

An unconfirmed tab can release only a mute that it applied to an open microphone.
A mute already seen in the call window, a later independent window mute or a temporary
push-to-talk grant rules out that fallback. Selecting the same room or repeating a
muted heartbeat cannot transfer ownership of the window's mute to the tab. A fresh
matching observation from the original window and the page can restore normal tracking.
Rechecking a pending sample against a window never counts as another page report.
When the window has identified a room, a different room cannot displace its hidden
tab as the source of the next mute.
If a tab has already lifted its own mute without a window, it retains that duty
even while its controls are hidden. A different unconfirmed tab may close the
microphone. It cannot resume it on its own until the previous page ends or the
new one is independently confirmed or explicitly selected.
If the second page closes while macOS is reading it, or the controls and the page
disagree, that window cannot claim the call. An independent mute still stops
capture of the microphone track. After a disputed window mute, a fresh matching
page and window must agree before the track can resume.

Chrome integration is optional. Without a registered host the app still uses the ordinary native observer, recording and video pipeline. During a call, loss of an extension heartbeat is never an unmute or a hangup. A fresh positive from the same bound native window may resume a previously page-muted microphone after the page evidence has expired only if both sources agreed while live. A different document with the same URL, another active room, an explicit page end or a manual pause cannot grant access. A background tab can hide changes from macOS. For sensitive speech use Pichi's microphone pause.

| Source | Transition evidence | No new usable observation |
| --- | --- | --- |
| Zoom desktop | Own enabled `onMuteAudio:` command in the Meeting menu of the bound focused call window, exact status-only Computer audio state, temporary-unmute HUD, microphone control semantics and local icon proof | Retain last state |
| Google Meet in Chrome | One Leave call button and one matching microphone control in the pinned Meet document, read through macOS Accessibility. When the browser window list is empty, an explicitly selected browser can bind its focused call window. Later polls keep the original window and document. | Retain last state |
| Registered native/web modules | Call phase and own microphone selectors in the platform descriptor; validation differs by surface | Retain last state |
| System audio or an application with several running copies | Only one unambiguous connected call can bind | Keep the default until binding, then retain the last state |
| Unregistered applications | No owned conference transition evidence | Remain enabled by default |

The monitor remembers transitions instead of requiring constant visibility of an unmuted icon. An initial explicit muted observation is a mute transition from the default enabled state. A new recording starts a new state history. The browser observer pins the identities of the accessibility frames that own the controls. Another tab or replacement frame with the same room URL cannot grant microphone access to the original recording. A page that closed the microphone with its own mute before any window reading confirmed it can take back exactly that mute with a fresh unmute, as long as it is the only connected page and was not reopened. macOS can hide the call window for the whole call, and without this rule one early mute silenced the recording to its end. This binds no window and grants nothing beyond the state before the mute. A readable window goes first: the page waits two seconds after its mute, and after a silence of ten seconds it has to report twice. The next mute of that page counts also while another tab is in a call. The other exception is a page that can no longer report an unmute: it reported its own unload or the end of its call, or it has sent nothing for ten seconds. The next connected page of the same service then takes its place if it is the only one and its room matches. When no window reading had named the room yet, the user has to select the new page, and a call that already ended stays closed. Until a call window reading taken after that moment agrees with the new page, the last microphone state stays in force. From then on a mute on the new page closes the microphone at once, also while another tab is in a call. If the first page was only hidden and reports the call again, its mute takes the call back at once, its unmute only when no other page is in a call. Selecting the page in the extension does not replace that reading.

One `MeetingCallObservationService` schedules discovery and active mute observation and owns the passive PTT listener. Platform modules register contracts through `PichiCallObservation`; the [platform report](../research/communication-platforms-2026-11.md) separates observed client surfaces, provisional rules and disabled research profiles.

Discovery is bounded and cached. Control geometry follows movement and resizing without fixed screen coordinates or user calibration. Zoom can use its rendered self-audio status even when its toolbar is hidden; a small owned HUD provides temporary-unmute evidence. The existing utility polling cadence remains bounded. Microphone icon fallback samples only a 48 by 48 crop, classified locally at 24 by 24. No OCR, image persistence, image upload or inference model is used. Chrome's native AX role is read through the bounded reader; full screen-reader mode is not enabled.

## Chrome call end and recording

Chrome can release its microphone during mute. Once the recording has observed a connected extension page, a Google Meet call in its window or conflicting pages, microphone release alone cannot start the automatic stop countdown. This also applies to a manual recording. A tab switch, removal, freeze or missing heartbeat is inconclusive. If no positive end arrives, use Stop in Pichi.

The recording checks its own page identity even after the discovery prompt expires. A verified matching room can also report an exit through Accessibility. A new or competing connected page cancels a pending countdown. Sharing a browser process does not transfer the right to end the recording. The existing grace after the browser itself quits and the audio fallback for other browsers remain in effect.

When recording all Chrome windows or system sound, a connected page seen before the first audio owner can only restrict a later match. It cannot arm the countdown on its own. The owner must subsequently match the original page or its independently verified room. Without a connected page, recording can still follow a call that starts later. If the initial pages conflict, stop the recording manually.

## Identifying speakers from call tiles on Mac

**Use names from call tiles** is off by default. It is available with **Sync microphone with call**. The recording freezes both preferences at admission. Switching off automatic detection does not prevent manual recording. In-room, memory-only, voice-masked, PII-redacted and speaker-label-disabled recordings do not start the tile reader. An observer for microphone control can still run without reading names.

The existing observation service binds a single call. The browser reader uses only the bound AX frame and checks the document before and after reading. It looks for the adapter's tile, name and speaking markers, skipping nested documents, text inputs and lists. A tile that is too deep or a branch with too many children is skipped and does not hide the rest of the page. Zoom uses the already bound native meeting window. It requires at least two tiles, at most one local renderer identified by a separate audio status, and no duplicate tile rectangles. A tile whose label cannot be read counts as a person without a name. In the gallery Zoom does not mark the user's own tile: see below how it is recognized. Missing or contradictory evidence leaves the voice unnamed. If Zoom has no explicit active-speaker status, an existing screen recording grant allows an in-memory check for a thin green outline. The app checks the window ID, owning process, bundle, layer and bounds, then checks the tile layout again. A muted tile or an open microphone alone provides no speaker proof. A window with exactly two tiles needs no image: see the call of two below. There is no screen permission request from the naming observer.

On an accepted pause or resume the coordinator calls `MeetingCallObservationService.shared.setSpeakerObservationPaused`. That cancels pending tile evidence, breaks the timeline and keeps mute observation running across the pause. A terminal notification from the selected browser document cancels name collection for that recording. Reopening a room at the same URL does not resume it. The microphone still accepts an earlier key-up timestamp for a hold that started before the end. This can exclude audio that was still in quarantine.

A single optional reader runs outside audio admission. It accepts at most two samples per second. A read taking over 1.5 s, a partial read or a gap longer than 2 s supplies no interval. A marker covers the time since the complete reading before it, because calls mark a person late. Two agreeing readings are required for the evidence without a marker. A pause ends every interval. The bounded timeline holds at most 20,000 turns and uses the host clock of the recording. Only the normal stop path can consume it once for the original session and owner. Recovery and later retries do not look up past calls. The observer writes no images, participant list, page layout or names to logs. The accepted display name and its source become meeting metadata.

A voice needs at least three seconds of explicit active-speaker markers from one tile. That tile must hold at least 70% of the time when the call marked anybody during the voice, and at least 40% of everything the voice said. Uncertain and overlapping words count as speech but never as evidence. These limits come from live Telemost, Meet and Zoom calls, where markers arrive late, miss short remarks and now and then name the wrong person.

For one selected application, a two-person interval can contribute to the coverage of a voice independently confirmed by those markers. This matters when another participant joins. Both sources must agree on the room. A recently selected browser document must explicitly report two participants, inactive sharing and zero active speakers. The native reader must see two distinct named tiles, exactly one identified as local, and no speaking indicator. A missing count, ambiguous self tile, another call or an incomplete read invalidates this evidence. Browser pair context alone names a voice only where every reading of the recording showed the same single other person: then the main voice of the call is that person, by the limits of the Zoom call of two below.

A Zoom call of two often shows no speaking indicator at all. There the only other tile can name the voice without a marker, when every reading of the recording showed at most two tiles and one other name, that person's microphone was open for at least three seconds and 70% of the speech, one Zoom process was recorded, and its audio held one recognized voice. A second voice with less than three seconds or 10% of that speech does not hide that person, and stays unnamed itself without markers. A slow reading or a refused image still counts the tiles it saw. Zoom shows no participant count to this reader. If Zoom never showed the tile of a third person, for example with participants without video hidden, and only that person spoke, their voice gets the name of the visible one.

The user's own tile marks a microphone voice as **You**. The voice needs three seconds of that marker over at least 40% of its certain speech, and at least 70% of the time when the call marked anybody during it. Overlapping speech is not counted. The call marks one tile for everyone at the same microphone, so a second microphone voice leaves both anonymous, unless it holds less than a second or 10% of what the microphone voices said. Zoom marks only people it hears, so its markers never name a microphone voice. If someone else alone spoke at the Mac, they are marked as the user. A user already known from the voice profile, a typed name and a manual correction stay. The own tile's name is not needed and is not stored.

When the call does not mark the user's tile, three things can recognize it, all during that recording only. The user's mute switch is followed by the microphone of exactly one tile. Or one tile holds at least 70% of what was marked while the microphone voices spoke, and no voice of the call belongs to it. Or the user typed **Your name in calls** in the meeting settings; the recording freezes up to five names at admission, and a namesake whose voice comes from the call is not taken for the user. A view that marks the user's tile without a name, such as Zoom's speaker view, does not end this search once another view stops marking it. In a Zoom call of two without an indicator the only microphone voice is then the user, unless more than half of it repeats the voice of the call.

Two voices of one tile both get its name. Once the user's tile is known, and when one voice of the call was said under several tiles, its words go to those people: a whole phrase where one tile holds it, otherwise word by word. A phrase without a marker belongs to the next tile marked within 1.5 s. A person needs two seconds of such speech; the split creates that participant or uses the one who already has the name. Words without a tile, words the user assigned and named voices stay. Words of the call's sound that were given to the user move to the tile they were said under, once the user's tile is known. The voice profile is never edited. A name that two tiles share is not used. An explicit match can replace the calendar's unconfirmed one-on-one guess. A matching invitation, manual correction or confirmed name stays. Without sufficient evidence the existing participant label or calendar result stays. The normal transcript actions correct a name or a word's speaker.

### Conference coverage on 2026-12-26

The table describes code and synthetic checks. No live call or screen was used for this revision. For earlier observations with different builds see the [platform report](../research/communication-platforms-2026-11.md).

| Surface | Implemented path | Synthetic evidence | Still requires a live client |
| --- | --- | --- | --- |
| Zoom desktop | Native window, local audio menu/status, optional active status or green tile outline | English and Russian commands and tiles, 1x/2x outlines, muted and multiple outlines, changed layout, missing permission | Gallery and speaker modes, sharing, hidden toolbar, moving windows and revoking access |
| Google Meet web | Bound document, unique Leave and mic buttons, marked tile with a labelled name | English and Russian buttons, nested and replaced frames, floating self, duplicate and missing indicators | Current Chrome and Safari AX classes, tab replacement, background, mic disabled on entry |
| Yandex Telemost web | Connected toolbar, bounded depth 20, mic beside Leave, marked tile | English and Russian buttons, deep and ambiguous controls, connecting screen, own tile and text isolation | Current Yandex Browser and Chrome layout, moderator controls, gallery and sharing |
| Kontur.Talk web | ktalk.ru and subdomains, connected and mic buttons | English and Russian button fixtures, subdomain, detector to exact PID | Tenant domain, own toolbar, joining muted and reconnecting |
| MTS Link web | Registered Link and Webinar hosts, connected and prejoin controls | English and Russian button fixtures, owner preview rejection | Duplicate self buttons, host and attendee views, prejoin and lobby transitions |
| Telegram for macOS | Native ru.keepcoder.Telegram call and ringing controls | English and Russian buttons, ringing and competing windows | One-to-one and group calls, local mic controls and separate call window |
| Cisco Webex | Native meeting clients, Leave button or pop-up, local mic and hold | English and Russian buttons and native process selection | Both app identities, hold/resume, pop-up and sharing toolbars |
| Teams Live web | Consumer site, hangup-button and microphone-button in the local toolbar | English and Russian controls with required identifiers, peer menu exclusion, prejoin and /v2/ | Localized labels, current toolbar ancestry, lobby and device changes |

Teams for Mac was observed in one real call on 2026-12-28 (client 26334, Russian interface, personal account). The module needs the page identifier `hangup-button`, read from `AXDOMIdentifier` at depth 16, as a button or, while the user shares, a pop-up. The labels of its microphone button are not confirmed in a live call. An unknown label retains the last state. Hold and incoming calls are not recognized in the app.

Only the first three adapters supply tile names. For each of the eight surfaces, verify a signed build with controlled test participants before claiming client support. Check the initial mute, loss of visibility while muted, explicit unmute, an independent manual mute and both audio tracks. Include a competing app and a stale saved source. Starting from the prompt must use the detected process or fail if it has gone. A manual start retains its source preference, and system audio retains its scope. Confirm the saved transcript after reopening and after a correction. The first explicit mute cannot retract audio already released before its protected boundary.

The offline suites include `MeetingConferenceMatrixTests`, `MeetingDetectedSourceStartTests`, `MeetingCallMicrophoneBindingTests`, `MeetingMicrophoneCaptureTests`, `MeetingMicrophoneWriterPrivacyTests`, `MeetingCallSpeakerPageTests`, `MeetingCallSpeakerNamerTests`, `MeetingZoomParticipantMonitorTests` and `MeetingZoomSpeakerFrameTests`. Run the selected synthetic cases using the [isolated regression runner](codex.md). The hardware probe in the microphone suite is separate.

## Audio boundary

The gate admits PCM under one policy, `latchedTransitions`; the earlier `freshObservations` lease policy was removed on 2026-12-12 because no recording selected it. The latched policy has no observation expiry or heartbeat requirement. A missing frame cannot close an enabled microphone or reopen a muted one.

The one-second owned-PCM quarantine remains bounded at 2 MiB and 512 buffers across copies, queued work and delivery. Invalid PCM and unverified acquisition timestamps are rejected. Diagnostics, persistence and live ASR share the admission boundary, with an additional writer/live recheck for retired queued buffers. Quota overflow rejects that block without changing the remembered mute state. A packet that the gate drops while the microphone is admitted is missing from the recording: each run of such losses counts once as dropped input of the track and marks the transcript incomplete. Audio that a mute keeps out does neither.

New macOS captures freeze `hostMonotonicV1` and one monotonic host origin before capture. VPIO acquisition anchors and native SCK/AVCapture synchronization clocks map source frames onto that recording axis before privacy admission. Adjacent proven source packets calibrate each finite frame interval; a producer, format or real source discontinuity starts a new boundary. Callback arrival time never moves audio on that axis. Each source retains one pending packet and bounded copied PCM. The last finite packet uses the measured adjacent rate when available. Invalid timing retires intake with a reported failure.

The immutable recording/source/producer packet carrier follows PCM copies, resampling, echo processing, the writer and live consumers. The gate compares mute boundaries with the same measured interval and rechecks queued output. Mute and absent source input remain gaps, including pauses shorter than the old chunk rotation threshold. Saved chunks retain their frame-to-host mapping; canonical analysis, word publication, protected coverage, VAD and segment playback consume it once. PCM sample indices remain compact inference coordinates. The saved host end supplies duration independently of calendar changes. A retained attempt pins the clock policy and every mapping anchor. A processor that cannot consume mapped input is refused before allocating ASR. Mobile capture and older saved sessions keep their existing optional-policy defaults.

ScreenCaptureKit stamps a microphone by counting samples at the nominal rate, so a device a few parts per million fast runs ahead of the host clock for the whole recording. The built-in microphone gains 17 ms an hour, and after about 40 minutes its packets end later than they are delivered. Sound has ended when it arrives, so against a mute such a packet counts as captured at its delivery. That is never earlier than its capture, so muted audio cannot pass for speech from before the mute. After an unmute it is too late by the smaller of the lead and the delivery delay, normally one packet. The recording keeps the stamp, and the recheck of queued output uses it, so before a mute and at Stop the recording ends earlier by at most the lead, on top of the 50 ms margin. If the stamps step back to the host clock, audio up to the last submitted stamp is refused without a report. A packet that ends more than one quarantine period after its delivery has no usable time and is dropped as a loss. Delivery shows nothing about a slow device, whose stamps stay behind the host clock.

Only ungated VPIO capture outside recordings (the external-reference trial and the opt-in hardware probe) keeps the parent's tap path with its continuous sample-count timestamps; the desktop engine starts no recording without a recording-time policy. Privacy-gated microphone capture requires the recording clock: the desktop engine freezes `hostMonotonicV1` for every new session, and a gated tap that reaches the sample-count path without a clock publishes nothing and reports one clock failure. The separate acquisition-timing generation of the VPIO tap (`MeetingMicrophonePrivacyTiming` and its verified-stamp rollback) was removed on 2026-12-12 for the same reason. Without a recording clock the gate still accepts an acquisition host time at most 20 ms from the canonical timestamp and carries it through copies as a gate-owned attachment; no production capture supplies one now.

Explicit mute and PTT release carry the earliest available acquisition boundary. Pending PCM after that boundary, including the existing 50 ms timing margin, is excluded. Delayed earlier boundaries narrow existing approvals. Ordinary stop refuses new grants and manual commands, drains already queued negative/historical observations through the existing gate, then closes callback delivery and preserves only the mature eligible prefix before retiring queues; abort revokes approvals.

## Echo cancellation and the volume of the call

A recording never changes the volume of the call. On the Mac's own speakers it uses ScreenCaptureKit and the parent's software echo canceller (AEC3), as FluidVoice does. Apple's voice processing (VPIO) lowers the sound of every other program while it runs, also at its smallest ducking level, so it remains only behind the kill switch `FLUIDVOICE_DISABLE_AEC3`.

The canceller has to hear the microphone together with the speaker sound, and the gate delays the microphone by a second. So the canceller runs before the gate and only in memory. `MeetingAECPrivacyAdmission` puts everything it returns (filtered, warm-up and unfiltered fallback) through the gate before diagnostics, the file and the live transcript. It also hears a muted microphone: the echo path stays learned, and a mute is no gap that would end the filtering for the rest of the route. The sound of a muted microphone is dropped with the canceller's working memory.

The canceller's output runs 8 to 12 ms behind its stamp. The gate therefore counts it as captured 20 ms earlier, plus the lead of the packets it was made from, so sound from before an unmute cannot arrive as sound from after it. If the route or the stream changes while the gate holds a packet, the packet continues as unfiltered speech of the same stream, or is kept as audio when the stream was replaced. The same holds for packets that went to the gate without the canceller, as in the second between new headphones and the replaced stream. The canceller holds a packet back for up to 100 ms while it waits for the speaker sound, so sound from before a mute or a Stop can reach the gate after that boundary. The gate still takes such a packet when it lies whole inside the confirmed prefix, once and in order, and Stop waits for it together with the other held sound. Everything after the prefix is refused as before, and after the wait or an abort nothing is taken.

A microphone that starts a little before the speaker sound is normal: its first packets stay unfiltered, and the filtering goes on. FluidVoice takes this for a failure and leaves the whole route unfiltered. Other failures (a gap in the time stamps, speaker sound that stays away, a microphone that does not run at 48 kHz) still end the filtering until the next route change. The recording then continues unfiltered and says so. It does not fall back to VPIO.

## Temporary unmute

Space key-down alone never enables recording. A rendered temporary-unmute transition or explicit audio state must confirm it. A confirmed temporary unmute keeps its muted base state, which is restored on the owned key-up or required-modifier-release boundary. A delayed release preserves historical exclusion without overriding a newer rendered unmute. Ordinary Space while persistently unmuted does not invent mute. Stale frames from a finished PTT interval cannot reopen it. Missing HUD/control observations alone do not change the remembered state.

## Presentation and limits

The canvas and compact pill show a normal microphone while recording is enabled and a red slashed microphone with a lock while muted. The muted meter is suppressed. Localized hints describe the retained admission state rather than claiming continuous platform confirmation.

This policy deliberately prioritizes continuity of the last observed state. A completely missed transition cannot be inferred from absent UI and will leave the previous state in effect. Default enabled admission can record before an initial mute observation, and unsupported platforms cannot currently detect transitions. Rendered UI and passive keyboard delivery do not provide sample-exact attestation of the conference's internal mute boundary.

## Verification

- `bash scripts/dev/test-meeting-microphone-privacy.sh`: optimized synthetic PCM checks of the latched policy, long hidden-control gaps, explicit boundaries, stamps ahead of their delivery, quota without an invented mute, reported losses, bounded memory and joined stop.
- `MeetingMicrophoneTapPrivacyClockTests`: the recording clock that gated capture needs, the ungated sample-count tap, the gated tap failing closed without a clock and the gate's 20 ms acquisition-time bound rejecting a stale sample-count timestamp.
- `MeetingMicrophoneHostClockLeadTests`: a fast device through the source clock, the gate and its recheck: no lost packet, muted audio stays out, and wrong stamps do not move later audio.
- `MeetingAECPrivacyAdmissionTests`: the canceller in front of the gate: a mute neither stops the filtering nor reaches the file, the transcript or the diagnostics; a route change and a failed canceller lose nothing.
- `MeetingMicrophoneLossReportTests`: the saved track of a fast device is complete, and audio dropped by the gate counts as dropped input.
- `MeetingMicrophoneMuteMonitorTests`: retained states, exact rendered/HUD selectors, source pinning, temporary unmute and stale-frame fences.
- `MeetingMicrophoneWriterPrivacyTests`: actual CAF/diagnostic output across hidden-control periods and explicit mute/unmute transitions.
- `MeetingMicrophoneCaptureTests`: native tap continuity across 90 virtual minutes, independent acquisition anchors, format changes, bounded packets and joined stop.
- `MeetingRecordingClockCoreTests` and `MeetingNativeCaptureClockTests`: frame mappings, native clock conversion, finite resampling tails, VAD coverage and real gaps.
- `MeetingAnalysisManifestTests`, `MeetingLiveAudioFIFOTests` and `PichiMeetingBufferedCaptionsTests`: persisted mapping, playback inversion, copied live input and mapped word coverage.
- `MeetingAEC3Tests` and the shared-clock writer/streaming cases exercise the production composition through privacy, real CAF output, canonical publication and session reload.
- Native signed-app acceptance checks hidden toolbar, compact Zoom, temporary/persistent unmute, resizing and native indicator appearance. The user's physical Space test remains separate from injected-key tests.
