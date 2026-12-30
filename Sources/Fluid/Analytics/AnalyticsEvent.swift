import Foundation

/// Allowed analytics event names.
nonisolated enum AnalyticsEvent: String {
    /// Sent once per active day with a dedicated installation ID.
    case activeUser = "active_user"
    case installationFirstLaunch = "installation_first_launch"
    case installationGuestStatusChanged = "installation_guest_status_changed"
    case dailySummary = "daily_summary"
    case onboardingStarted = "onboarding_started"
    case onboardingStepViewed = "onboarding_step_viewed"
    case onboardingStepCompleted = "onboarding_step_completed"
    case onboardingCompleted = "onboarding_completed"
    case onboardingTryoutFinished = "onboarding_tryout_finished"
    case modelDownloadFinished = "model_download_finished"
    case dictationPerformanceDailySummary = "dictation_performance_daily_summary"
    case feedbackSubmitted = "feedback_submitted"
    /// A Feedback form message answered as a PostHog API survey, so it shows in PostHog Surveys.
    case surveySent = "survey sent"
    case errorOccurred = "error_occurred"
    case meetingPromptClosed = "meeting_prompt_closed"
    case meetingRecordingFinished = "meeting_recording_finished"
    case meetingProcessingFinished = "meeting_processing_finished"
    case appCrashed = "app_crashed"

    var isInstallationEvent: Bool {
        self == .installationFirstLaunch || self == .installationGuestStatusChanged
    }
}

nonisolated enum AnalyticsErrorArea: String {
    case meetingStart = "meeting_start"
    case meetingStartConfiguration = "meeting_start_configuration"
    case meetingSourceApplications = "meeting_source_applications"
    case meetingStop = "meeting_stop"
    case meetingRetry = "meeting_retry"
    case meetingProcessing = "meeting_processing"
    case meetingSave = "meeting_save"
    case meetingUnexpectedStop = "meeting_unexpected_stop"
    case meetingMicrophoneToggle = "meeting_microphone_toggle"
    case summary
    case feedback
}

nonisolated struct AnalyticsErrorCode: Equatable, Sendable {
    let domain: String
    let code: String
}

nonisolated enum AnalyticsMeetingDetection: String, Sendable {
    case app
    case browser
}

nonisolated enum AnalyticsMeetingPromptKind: String, Sendable {
    case record
    case setup
}

nonisolated enum AnalyticsMeetingPromptOutcome: String, Sendable {
    case started
    case startFailed = "start_failed"
    case setup
    case dismissed
    case dontShowAgain = "dont_show_again"
    case timedOut = "timed_out"
    case callEnded = "call_ended"
    case replaced
    case cancelled
}

nonisolated enum AnalyticsMeetingCaptureMode: String, Sendable {
    case onlineCall = "online_call"
    case systemAudio = "system_audio"
    case inRoom = "in_room"
}

nonisolated enum AnalyticsMeetingDuration: String, Sendable {
    case underOneMinute = "under_1m"
    case oneToFiveMinutes = "1_5m"
    case fiveToFifteenMinutes = "5_15m"
    case fifteenToThirtyMinutes = "15_30m"
    case thirtyToSixtyMinutes = "30_60m"
    case sixtyToHundredTwentyMinutes = "60_120m"
    case overHundredTwentyMinutes = "120m_plus"

    init(seconds: TimeInterval) {
        switch max(0, seconds) / 60 {
        case ..<1: self = .underOneMinute
        case ..<5: self = .oneToFiveMinutes
        case ..<15: self = .fiveToFifteenMinutes
        case ..<30: self = .fifteenToThirtyMinutes
        case ..<60: self = .thirtyToSixtyMinutes
        case ..<120: self = .sixtyToHundredTwentyMinutes
        default: self = .overHundredTwentyMinutes
        }
    }
}

nonisolated enum AnalyticsMeetingStopKind: String, Sendable {
    case stopped
    case stopFailed = "stop_failed"
    case unexpected
}

nonisolated enum AnalyticsMeetingMuteObservation: String, Sendable {
    case off
    case notBound = "not_bound"
    case bound
}

nonisolated enum AnalyticsMeetingProcessingOutcome: String, Sendable {
    case completed
    case failed
    case cancelled
    case partial
    case superseded
}

nonisolated enum AnalyticsMeetingProcessingStage: String, Sendable {
    case pending
    case saving
    case identifyingSpeakers = "identifying_speakers"
    case transcribing
    case finalizing
    case completed
}

nonisolated enum AnalyticsMeetingProcessingTrigger: String, Sendable {
    case afterRecording = "after_recording"
    case retry
}

nonisolated struct AnalyticsMeetingPrompt: Equatable, Sendable {
    let meetingApp: String
    let detection: AnalyticsMeetingDetection
    let kind: AnalyticsMeetingPromptKind
    let outcome: AnalyticsMeetingPromptOutcome
}

nonisolated struct AnalyticsMeetingRecording: Equatable, Sendable {
    let meetingApp: String
    let captureMode: AnalyticsMeetingCaptureMode
    let duration: AnalyticsMeetingDuration?
    let stopKind: AnalyticsMeetingStopKind
    let muteSync: Bool
    let muteObservation: AnalyticsMeetingMuteObservation
    let callMuteSeen: Bool
    let manualMuteUsed: Bool
}

nonisolated struct AnalyticsMeetingProcessing: Equatable, Sendable {
    let meetingApp: String
    let captureMode: AnalyticsMeetingCaptureMode
    let duration: AnalyticsMeetingDuration?
    let outcome: AnalyticsMeetingProcessingOutcome
    let stage: AnalyticsMeetingProcessingStage
    let trigger: AnalyticsMeetingProcessingTrigger
}

nonisolated struct AnalyticsCrashReport: Equatable, Sendable {
    let identity: String
    let exceptionType: String
    let signal: String
    let objcException: String
    let appVersion: String
    let appBuild: String
}

enum AnalyticsBuildPolicy {
    /// Release artifacts identify the beta cohort in their installed version
    /// (e.g. 1.6.10-beta.1). The updater preference only selects future updates;
    /// enabling it on a stable installation must not turn on beta telemetry.
    static func automaticallyCollectsDictationPerformance(appVersion: String) -> Bool {
        appVersion
            .lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .contains("beta")
    }
}

enum DictationPerformanceLogSummary {
    static func line(
        asrMilliseconds: Int?,
        aiMilliseconds: Int?,
        readyMilliseconds: Int,
        outcome: String
    ) -> String {
        let asr = asrMilliseconds ?? -1
        let ai = aiMilliseconds ?? -1
        let measured = max(asr, 0) + max(ai, 0)
        let appOverhead = max(readyMilliseconds - measured, 0)
        let slowest: String
        if ai >= asr, ai >= appOverhead, ai >= 0 {
            slowest = "ai"
        } else if asr >= appOverhead, asr >= 0 {
            slowest = "asr"
        } else {
            slowest = "app_overhead"
        }
        return "DICTATION_SUMMARY asrMs=\(asr) aiMs=\(ai) "
            + "appOverheadMs=\(appOverhead) readyMs=\(readyMilliseconds) "
            + "slowest=\(slowest) outcome=\(outcome)"
    }
}

enum AnalyticsUsageMode: String {
    case dictation
    case command
    case edit
    case meeting
    case liveMeeting = "live_meeting"
}

enum AnalyticsReviewSource: String {
    case home, stats, notification, popup
}

/// Year in Review activity. Carries which slide, never what the slide says.
enum AnalyticsReviewEvent {
    case available
    case played(AnalyticsReviewSource)
    case finished
    case closed(ReviewScene.Kind)
    case shareOpened(ReviewScene.Kind)

    enum Metric: String {
        case available, played, finished, closed
        case shareOpened = "share_opened"
    }

    var metric: Metric {
        switch self {
        case .available: .available
        case .played: .played
        case .finished: .finished
        case .closed: .closed
        case .shareOpened: .shareOpened
        }
    }

    var detail: String {
        switch self {
        case .available, .finished: ""
        case let .played(source): source.rawValue
        case let .closed(slide), let .shareOpened(slide): slide.rawValue
        }
    }
}

enum AnalyticsModelRole: String {
    case transcription
    case aiPostProcessing = "ai_post_processing"
}

enum AnalyticsFluidIntelligenceModel: String {
    case pico
    case mini

    init?(modelID: String?) {
        guard let modelID else { return nil }
        switch modelID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "fluid-1-pico-96k-dflash":
            self = .pico
        case "fluid-1-mini-96k-dflash":
            self = .mini
        default:
            return nil
        }
    }
}

enum AnalyticsInsertionPath: String {
    case clipboard
    case direct
    case clipboardFallback = "clipboard_fallback"
    case notAttempted = "not_attempted"
}

enum AnalyticsInsertionOutcome: String {
    case dispatched
    case emptyText = "empty_text"
    case accessibilityNotTrusted = "accessibility_not_trusted"
    case clipboardSnapshotFailed = "clipboard_snapshot_failed"
    case clipboardWriteFailed = "clipboard_write_failed"
    case pasteCommandFailed = "paste_command_failed"
    case targetUnavailable = "target_unavailable"
    case targetRestoreFailed = "target_restore_failed"
    case noEditableTarget = "no_editable_target"
    case pasteNotLanded = "paste_not_landed"
    case partialInsertion = "partial_insertion"
}

nonisolated struct AnalyticsModelDescriptor: Equatable {
    let provider: String
    let model: String

    init(provider: String, model: String) {
        let provider = Self.normalized(provider)
        let model = Self.normalized(model)
        self.provider = Self.approvedProviders.contains(provider) ? provider : "custom_provider"
        self.model = Self.approvedModels.contains(model) ? model : "custom_model"
    }

    /// Custom endpoint labels, locally served model names and paths can contain
    /// customer names or private project data. Only shipped public identifiers
    /// are analytics dimensions. New providers/models require explicit review.
    /// "pichi" is GigaAM's provider in rows recorded before it was credited to its publisher.
    private static let approvedProviders: Set<String> = [
        "salutedevices", "pichi", "nvidia", "apple", "openai", "qwen", "cohere", "fluid_audio",
        "anthropic", "xai", "groq", "cerebras", "google", "openrouter", "ollama", "lmstudio",
        "fluid", "custom_provider", "unknown",
    ]
    private static let approvedModels: Set<String> = [
        "parakeet-tdt", "parakeet-tdt-v2", "parakeet_tdt", "fluid-parakeet-mini", "fluid-parakeet-pico",
        "parakeet-realtime", "qwen3-asr", "cohere-transcribe-6bit", "nemotron-3.5-offline",
        "nemotron-3.5-streaming", "nemotron-3.5-streaming-320", "gigaam-v3-eou",
        "apple-speech", "apple-speech-analyzer", "whisper-tiny", "whisper-base", "whisper-small",
        "whisper-medium", "whisper-large-turbo", "whisper-large",
        "fluid-1-pico-96k-dflash", "fluid-1-mini-96k-dflash",
        "gpt-4.1", "claude-sonnet-4-20250514", "grok-3-fast", "openai/gpt-oss-120b",
        "gpt-oss-120b", "gemini-2.5-flash", "openai/gpt-oss-20b", "qwen3.5:4b",
        "unknown", "custom_model",
    ]

    private static func normalized(_ value: String) -> String {
        let normalized = value
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: " ", with: "_")
        return normalized.isEmpty ? "unknown" : normalized
    }
}

enum AnalyticsOnboardingStep: String {
    case welcome
    case language
    case voiceModel = "voice_model"
    case permissions
    case ownerVoice = "owner_voice"
    case playground
    case aiEnhancement = "ai_enhancement"
    case meetingLocation = "meeting_location"
    case account
}

enum AnalyticsOnboardingOrigin: String {
    case firstRun = "first_run"
    case manualRestart = "manual_restart"
}

enum AnalyticsOnboardingOutcome: String {
    case continued
    case skipped
    case completed
}

enum AnalyticsOnboardingTryoutOutcome: String {
    case success
    case empty
    case error
    case cancelled
    case skippedBeforeAttempt = "skipped_before_attempt"
    case skippedAfterAttempt = "skipped_after_attempt"
}

enum AnalyticsOnboardingTryoutStartMethod: String {
    case hotkey
    case button
}

enum AnalyticsOnboardingTryoutFailureStage: String {
    case audioStart = "audio_start"
    case transcription
    case postProcessing = "post_processing"
}

enum AnalyticsModelDownloadSource: String {
    case onboarding
    case settings
    case automatic
}

enum AnalyticsModelDownloadOutcome: String {
    case succeeded
    case failed
    case cancelled
    case interrupted
}
