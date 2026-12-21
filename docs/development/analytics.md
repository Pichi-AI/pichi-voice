# Distribution analytics

Pichi Voice retains the upstream typed, low-volume analytics pipeline. It sends explicit events through PostHog's [batch ingestion API](https://posthog.com/docs/api/capture). There is no analytics SDK, autocapture, session replay, exception autocapture, or remote configuration in this application.

## Trusted configuration

Analytics is disabled unless the trusted application bundle contains all three settings:

| Build setting | Meaning |
| --- | --- |
| `PICHI_POSTHOG_ENABLED` | Explicit `YES` enables the configured analytics destination. |
| `PICHI_POSTHOG_PROJECT_TOKEN` | An ingestion project token beginning with `phc_`. Personal/admin tokens are rejected. |
| `PICHI_POSTHOG_HOST` | Explicit HTTPS ingestion origin, without credentials, query, fragment or path. |

The shared Pichi PostHog project uses the EU ingestion origin `https://eu.i.posthog.com`. No upstream key or default cloud-region destination is used. Importing a brand/theme package cannot change these fields, enable telemetry or alter detailed consent. A separately distributed white-label build chooses its own trusted analytics configuration.

The Pichi application stores secrets in Infisical. Its README documents `https://infisical.int.aspirity.com`, project `a155711f-4926-4edb-bb2f-b2cdb82ed76b`, and the `local` environment. The server uses `POSTHOG_KEY`, `POSTHOG_HOST`, and `POSTHOG_ENABLED`; its optional `POSTHOG_PERSONAL_API_KEY` is an administrative credential and must never enter a client build. Project credentials are not checked into this repository.

Prepare only the ingestion token and origin in the current isolated worktree:

```bash
export PICHI_INFISICAL_DOMAIN=https://infisical.int.aspirity.com
export PICHI_INFISICAL_PROJECT_ID=a155711f-4926-4edb-bb2f-b2cdb82ed76b
export PICHI_INFISICAL_ENVIRONMENT=local
bash scripts/dev/analytics-config.sh infisical
```

The helper uses the existing Infisical login and fetches only `POSTHOG_KEY` and `POSTHOG_HOST`. It creates `.build/private/pichi-posthog.xcconfig` with mode `0600`, reports the origin without printing the token, and removes its previous output if refreshing fails. Nothing is sent while preparing the configuration. It does not log in, mutate shared secrets, or request the administrative token.

For a CI runner or an already resolved approved configuration, inject the same ingestion values as `PICHI_POSTHOG_PROJECT_TOKEN` and `PICHI_POSTHOG_HOST` in the process environment, then run `bash scripts/dev/analytics-config.sh env`. Do not put keys on a shell command line. The helper's explicit invocation prepares enabled configuration; set `PICHI_POSTHOG_ENABLED=no` for a disabled distribution.

Pass the generated file to Xcode with `-xcconfig .build/private/pichi-posthog.xcconfig`, using DerivedData and package checkouts inside the same worktree. Avoid printing expanded build settings or sharing build logs that contain the token. Do not use an analytics-enabled distribution as the integration-test host. Standard `macos.sh` and CI tests remain unconfigured and offline.

PostHog project ingestion tokens are public client credentials for sending events, rather than privileged API credentials. They can still be extracted from a distributed app, so the build helper is for configuration hygiene, not a claim that the token remains secret after distribution.

## Payload and consent

- In a configured Mac distribution, the first launch of a build that supports installation analytics queues one installation event and attempts delivery immediately. Existing copies enter the same flow on the first launch after updating. Network failures retain the original event for retry. The installation ID is a random UUID stored in an installation-level SQLite database. Signing in or out keeps that ID. Installation events include a Boolean guest flag and app version, with no account or hardware details. The first event reflects the local mode at launch, which can precede automatic account restoration. A confirmed change of mode sends a separate event using the same ID.
- Each active local day produces one profile-scoped `daily_summary` event once the local date changes. Without detailed collection it carries only the activity signal and is uploaded after the local week ends. The upstream beta policy also sends aggregate timing distributions if the installed bundle version contains the beta marker.
- Detailed collection defaults to on when the legacy `ShareAnonymousAnalytics` preference is absent. Existing explicit saved `true` or `false` choices keep their meaning, including settings backup restores. Re-enabling detailed collection uses the existing settings consent flow. Disabling it advances the consent generation, cancels uploads, securely removes queued detailed events and aggregates, and strips the detailed totals from queued daily summaries, which return to the weekly hold. Installation events, basic daily activity, error and crash reports and beta aggregates continue.
- `error_occurred` is queued when starting, stopping, retrying, processing or saving a meeting recording, building its start configuration, listing source applications, toggling its microphone, creating a summary or sending feedback fails, independent of the detailed analytics choice. It is profile-scoped and uploaded with the next batch. It carries `area`, `error_domain` and `error_code`: app Swift error types send their type name and case label without payload, reviewed system and app domains send their name and number, and any other domain or a code that is not a short identifier becomes `other`. Error text is never sent. The same area, domain and code are queued at most once per local day. Cancellation is not reported, and failures of analytics delivery itself are only logged locally.
- Meeting events are detailed analytics: they are recorded only while detailed collection is on, queued at once rather than buffered until the week ends, and removed with other detailed events when it is turned off. `meeting_prompt_closed` is sent once for each recording suggestion that became visible, when it closes: `meeting_app`, `detection` (`app`, `browser`), `prompt_kind` (`record`, `setup`) and `outcome` (`started`, `start_failed`, `setup`, `dismissed`, `dont_show_again`, `timed_out`, `call_ended`, `replaced`, `cancelled`). `cancelled` means the app closed the suggestion itself, for example when Pichi Meet is turned off. A suggestion closed by a profile switch is not sent: analytics accepts no events while the profile changes. A failed start stays the outcome unless a later attempt from the same suggestion starts. Suggestions held back by a full-screen app or the dictation overlay and never shown are not sent. `meeting_recording_finished` is sent when capture ends: `meeting_app`, `capture_mode` (`online_call`, `system_audio`, `in_room`), `duration_bucket` (`under_1m`, `1_5m`, `5_15m`, `15_30m`, `30_60m`, `60_120m`, `120m_plus`), `stop_kind` (`stopped`, `stop_failed`, `unexpected`), `mute_sync`, `mute_observation` (`off`, `not_bound`, `bound`: whether the call microphone observer found the call it follows), `call_mute_seen` (the call service showed the person's microphone muted during the call; hold, an incoming call or the end of the call do not count) and `manual_mute_used`. `meeting_processing_finished` is sent for each processing run: `meeting_app`, `capture_mode`, `duration_bucket`, `outcome` (`completed`, `failed`, `cancelled`, `partial`, `superseded`), `stage` (where processing ended) and `trigger` (`after_recording`, `retry`). `meeting_app` is the identifier of a registered call module, `other` for anything else and `none` when no call service was identified; titles, participants, links, window names and session IDs are never sent. A recording still open when the app quits is not reported.
- `app_crashed` is queued when MetricKit delivers a crash diagnostic, which happens on a later launch after the crash, independent of the detailed analytics choice. It carries `exception_type` (Mach exception name), `signal` (signal name), `objc_exception` (name of a reviewed Foundation exception), `crashed_app_version` and `crashed_build`; unknown values become `other` and missing ones `none`. The call stack, termination reason, memory region, exception message and class name are never sent. Each crash is queued once, identified by a local hash of its diagnostic that is not uploaded. A one-line summary with the same codes is also written to the local diagnostics log.
- Requests use an ephemeral session without shared cookies, credentials or cache. Redirects are refused.
- [Anonymous events](https://posthog.com/docs/data/anonymous-vs-identified-events) carry a random ID scoped to either the local app profile or the installation and `$process_person_profile: false`. There are no person updates. Geographic enrichment is disabled and no IP address is added to the payload; the destination necessarily sees the network connection's source address.
- `feedback_submitted` is sent only when a person presses Send in the Feedback form, independent of the detailed analytics choice. It carries the text the person wrote, the call they picked, and app, macOS and model versions only when they turned that option on. Its own allowlist admits no usage counters or identifiers, and each message gets a new random ID, so feedback cannot be joined to a profile or installation. A PostHog realtime Slack destination forwards it to the team channel. The Pichi distribution names the PostHog survey «Pichi Voice: отзыв из приложения» as `feedbackSurveyID`, and when a distribution names one, the same message is sent as `survey sent`, an answer to that PostHog API survey (`$survey_response` is the text, `$survey_response_1` the category, `$survey_submission_id` the event ID), so it also appears in PostHog Surveys; the plain `feedback_category` and `feedback_text` fields stay for the Slack destination. Builds without analytics fall back to a mail draft to hello@pichi.ai.
- Only typed events and approved property keys are captured. Audio, transcripts, selected text, prompts, AI output, dictionaries, filenames/paths, recording URLs, window titles, customer names and email addresses have no capture API. Events carry `app_product: desktop_voice` and the trusted `app_bundle_id` so desktop usage can be separated from the existing Pichi web project without capturing imported brand names.
- Provider/model dimensions allow only reviewed shipped public identifiers. Custom endpoint labels, models and paths become `custom_provider` / `custom_model`. Previously queued custom identifiers and person updates are sanitized before upload.

## What to measure in PostHog

In the shared project scope Mac charts to `app_product = desktop_voice` and
`app_bundle_id = ai.pichi.voice`. The random analytics ID stays with a local
app profile, including across app updates. One person can appear as multiple
profiles across devices or when switching between a guest and a signed-in
profile. Use the measurement date below for daily charts because uploads can
arrive later. Count distinct `distinct_id` values on `daily_summary` (and on `active_user` rows queued by older builds) for active profiles, and on `installation_first_launch` for installations observed since rollout. For current guest status, use the latest installation event for each installation ID. Older builds without installation metrics are represented only after they update and launch.

| Event | Measures | Date or dimensions |
| --- | --- | --- |
| `installation_first_launch` | First observed launch of an installation, including existing installations after update | Installation `distinct_id`, `is_guest`, `app_version` |
| `installation_guest_status_changed` | Confirmed transitions between guest and signed-in mode | Same installation `distinct_id`, current `is_guest`, `app_version` |
| `daily_summary` | Active profiles and return frequency; with detailed collection also daily dictations, commands, edits, file transcriptions and live meeting starts | `activity_date` (one per active local day) and `activity_kind`; detailed days add `dictation_count`, `command_count`, `edit_count`, `meeting_count` and `live_meeting_count`, summed by `activity_date` |
| `onboarding_started`, `onboarding_step_viewed`, `onboarding_step_completed`, `onboarding_completed`, `onboarding_tryout_finished` | Setup progression and tryout results | `flow_id`, `origin`, typed step and outcome where present |
| `model_download_finished` | Model setup completion, cancellations and failures | `download_id`, approved model, source, outcome and duration |
| `error_occurred` | Failed meeting recording steps, summaries and feedback delivery | `area`, `error_domain`, `error_code`; at most one per local day for the same failure |
| `meeting_prompt_closed` | How people answer recording suggestions, by call service | `meeting_app`, `detection`, `prompt_kind`, `outcome` |
| `meeting_recording_finished` | Recording length, how recordings end and whether call mute works | `meeting_app`, `capture_mode`, `duration_bucket`, `stop_kind`, `mute_sync`, `mute_observation`, `call_mute_seen`, `manual_mute_used` |
| `meeting_processing_finished` | Processing results and the stage where they end | `meeting_app`, `capture_mode`, `duration_bucket`, `outcome`, `stage`, `trigger` |
| `app_crashed` | Crash reported by MetricKit on a later launch | `exception_type`, `signal`, `objc_exception`, `crashed_app_version`, `crashed_build`; one per crash |
| `feedback_submitted` | Messages sent from the Feedback form | Random per-message `distinct_id`, `feedback_category`, `feedback_text`, `app_version` |
| `dictation_performance_daily_summary` | Beta recognition or enhancement performance | Local measurement date, app version and applicable model dimensions |

`daily_summary` replaced `active_user`, `usage_daily_summary`, `model_usage_daily_summary` and `insertion_latency_daily_summary`. `model_download_started` was dropped because `model_download_finished` carries the outcome and duration. Rows that older builds queued as `active_user` still upload after their week ends, so active-profile charts that span the update count both events. A summary without detailed totals waits until its local week ends; one with detailed totals uploads as soon as its day is finished. If the clock moves back to a day that was already summarized, a second summary for that day is sent only when it carries new totals. The upstream summary also builds `model_usage`, `transcription_models`, `ai_models` and `insertion_latency`. These nested keys are not in Pichi's upload allowlist, so the transport removes them before sending, and model usage and insertion latency do not currently reach PostHog.

`meeting_count` keeps its historical meaning of file transcription attempts after provider and format checks.
`live_meeting_count` counts accepted live recording starts, including a
successful Record Again. It is a daily aggregate that becomes eligible for
upload when the local date changes. Rejected starts and duplicate start
requests are excluded. The metric covers adoption; success of saving audio
and transcription, elapsed recording time and cloud upload are separate
product outcomes. Detailed charts cover profiles that have not turned detailed analytics off.

This collection is implemented in the macOS app. iPhone and iPad require
mobile target integration and matching privacy disclosures before activation.

## Verification

`bash Tests/run_analytics_config_tests.sh` checks fail-closed configuration, personal-token rejection, no upstream fallback, secure origins, private identifier collapse, older queued payload sanitization, no-cookie transport and refused redirects. `AnalyticsDatabaseTests` checks the stored anonymous flags, local aggregation and detailed opt-out behavior. `AnalyticsErrorCodeTests` and `AnalyticsMeetingReportingTests` check error and meeting events: their values, the upload allowlist, immediate readiness and the opt-out purge. `MeetingCoordinatorReportingTests`, `MeetingDetectionPromptReportingTests` and `MeetingPromptCommunicationModuleTests` check that the meeting coordinator, the recording suggestion and the detector report them. `SettingsBackupRoundTripTests` checks missing-key consent defaults and preservation of explicit legacy choices in isolated preference suites without accessing application settings. Verify live ingestion using synthetic activity from an isolated configuration and confirm the event UUID and expected sanitized properties in the owning PostHog project. Scope synthetic activity to a dedicated test bundle ID so normal product charts exclude it. An HTTP success alone does not verify ingestion.
