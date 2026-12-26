import AVFoundation
import Foundation
import ScreenCaptureKit

nonisolated extension AnalyticsCrashReport {
    static let exceptionTypeNames: [Int32: String] = [
        EXC_BAD_ACCESS: "EXC_BAD_ACCESS", EXC_BAD_INSTRUCTION: "EXC_BAD_INSTRUCTION",
        EXC_ARITHMETIC: "EXC_ARITHMETIC", EXC_EMULATION: "EXC_EMULATION", EXC_SOFTWARE: "EXC_SOFTWARE",
        EXC_BREAKPOINT: "EXC_BREAKPOINT", EXC_SYSCALL: "EXC_SYSCALL", EXC_MACH_SYSCALL: "EXC_MACH_SYSCALL",
        EXC_RPC_ALERT: "EXC_RPC_ALERT", EXC_CRASH: "EXC_CRASH", EXC_RESOURCE: "EXC_RESOURCE",
        EXC_GUARD: "EXC_GUARD", EXC_CORPSE_NOTIFY: "EXC_CORPSE_NOTIFY",
    ]

    static let signalNames: [Int32: String] = [
        SIGHUP: "SIGHUP", SIGINT: "SIGINT", SIGQUIT: "SIGQUIT", SIGILL: "SIGILL", SIGTRAP: "SIGTRAP",
        SIGABRT: "SIGABRT", SIGFPE: "SIGFPE", SIGKILL: "SIGKILL", SIGBUS: "SIGBUS", SIGSEGV: "SIGSEGV",
        SIGSYS: "SIGSYS", SIGPIPE: "SIGPIPE", SIGTERM: "SIGTERM", SIGXCPU: "SIGXCPU", SIGXFSZ: "SIGXFSZ",
    ]

    static let approvedObjCExceptions: Set<String> = Set([
        NSExceptionName.genericException, .rangeException, .invalidArgumentException,
        .internalInconsistencyException, .mallocException, .objectInaccessibleException,
        .objectNotAvailableException, .destinationInvalidException, .portTimeoutException,
        .invalidSendPortException, .invalidReceivePortException, .portSendException, .portReceiveException,
        .characterConversionException, .fileHandleOperationException, .invalidArchiveOperationException,
        .invalidUnarchiveOperationException, .undefinedKeyException,
    ].map(\.rawValue))

    static func reportedVersion(_ value: String) -> String {
        guard value.utf8.count <= 32,
              value.range(of: #"^[0-9]+(?:\.[0-9]+)*(?:-(?:alpha|beta|rc)(?:\.[0-9]+)?)?(?:\+[0-9]+)?\z"#,
                          options: .regularExpression) != nil else { return "other" }
        return value
    }
}

nonisolated extension AnalyticsErrorCode {
    static let approvedDomains: Set<String> = [
        NSURLErrorDomain, NSCocoaErrorDomain, NSPOSIXErrorDomain, NSOSStatusErrorDomain, NSMachErrorDomain,
        AVFoundationErrorDomain, SCStreamErrorDomain,
        "ASRService", "AppleSpeechProvider", "DashboardRecommendation", "FluidAudioProvider", "HF",
        "HistoryDatabase", "HistoryPersistence", "HistoryRecovery", "InferenceAPIController", "LLMClient",
        "LocalAPIAudioDecoder", "MeetingTitle", "MenuBarManager", "ModelDL", "NemotronProvider",
        "ParakeetRealtimeProvider", "PichiGigaAMProvider", "ProtectedRecording", "TranscriptionProvider",
        "WhisperProvider",
    ]

    // Even an alphanumeric word can be a name. Review labels before accepting
    // them from older database rows. Numeric system codes carry no description.
    private static let cases: [String: Set<String>] = [
        "MeetingCaptureError": [
            "captureAlreadyActive", "noActiveCapture", "wrongActiveSession", "applicationNotSelected",
            "applicationUnavailable", "applicationAmbiguous", "noCaptureDisplay", "microphoneUnavailable",
            "microphonePermissionDenied", "screenCapturePermissionDenied", "insufficientDiskSpace",
            "captureStartFailed", "captureStopFailed", "unsupportedAudioFormat", "writerFailed",
        ],
        "MeetingProcessingError": [
            "unsupportedLanguage", "noRecoverableAudio", "dictationActive", "modelUnavailable",
            "providerDoesNotSupportLanguage", "audioUnreadable", "noSpeech",
        ],
        "MeetingCoordinatorError": [
            "featureDisabled", "recordingAlreadyActive", "noActiveMeeting", "noRecoverableAudio",
            "activityInProgress", "dictationActive", "noCorrectionToUndo", "maintenanceInProgress",
            "unsupportedRetranscriptionLanguage", "retainedTranscriptionDeferred", "summaryInProgress",
        ],
        "MeetingPostProcessingError": ["inputTooLarge", "notReady", "invalidOutput", "checkpointFailed"],
        "MeetingModelResidencyError": ["busy", "staleGrant", "terminating", "unsupportedProvider"],
        "MeetingSessionStoreError": ["sessionAlreadyExists", "unsupportedSchema", "sessionDeleted", "historyUnavailable"],
        "LLMError": ["invalidURL", "invalidResponse", "httpError", "networkError", "encodingError", "timeout", "invalidRequest"],
        "Failure": ["notConfigured", "invalid", "rateLimited", "rejected", "server", "connection", "unconfirmed", "mailUnavailable", "messageRejected"],
    ]

    var reviewed: Self {
        let labels = Self.cases[self.domain]
        let domain = labels != nil || Self.approvedDomains.contains(self.domain) ? self.domain : "other"
        let number = Int(self.code).map { String($0) }
        return Self(domain: domain, code: labels?.contains(self.code) == true ? self.code : number ?? "other")
    }
}

/// Rebuild the technical part of the existing PostHog batch on every attempt.
/// No text log, diagnostic file, session identifier or feedback answer is an input.
nonisolated extension AnalyticsEvent {
    var isTechnicalReport: Bool {
        switch self {
        case .errorOccurred, .appCrashed, .meetingPromptClosed, .meetingRecordingFinished, .meetingProcessingFinished: true
        default: false
        }
    }

    func technicalProperties(_ stored: [String: Any]) -> [String: Any]? {
        guard let id = stored["distinct_id"] as? String, UUID(uuidString: id) != nil else { return nil }
        func text(_ key: String) -> String { stored[key] as? String ?? "other" }
        func label<T: RawRepresentable>(_ key: String, _ type: T.Type) -> String where T.RawValue == String {
            T(rawValue: text(key))?.rawValue ?? "other"
        }
        var result: [String: Any] = [
            "distinct_id": id, "platform": "macos", "$os": "macOS", "schema_version": 2,
            "app_version": AnalyticsCrashReport.reportedVersion(text("app_version")),
        ]
        switch self {
        case .errorOccurred:
            let error = AnalyticsErrorCode(domain: text("error_domain"), code: text("error_code")).reviewed
            result["area"] = label("area", AnalyticsErrorArea.self)
            result["error_domain"] = error.domain
            result["error_code"] = error.code
            return result
        case .appCrashed:
            let exception = text("exception_type"), signal = text("signal"), objc = text("objc_exception")
            result["exception_type"] = exception == "none" || AnalyticsCrashReport.exceptionTypeNames.values.contains(exception) ? exception : "other"
            result["signal"] = signal == "none" || AnalyticsCrashReport.signalNames.values.contains(signal) ? signal : "other"
            result["objc_exception"] = objc == "none" || AnalyticsCrashReport.approvedObjCExceptions.contains(objc) ? objc : "other"
            result["crashed_app_version"] = AnalyticsCrashReport.reportedVersion(text("crashed_app_version"))
            result["crashed_build"] = AnalyticsCrashReport.reportedVersion(text("crashed_build"))
            return result
        case .meetingPromptClosed:
            result["detection"] = label("detection", AnalyticsMeetingDetection.self)
            result["prompt_kind"] = label("prompt_kind", AnalyticsMeetingPromptKind.self)
            result["outcome"] = label("outcome", AnalyticsMeetingPromptOutcome.self)
        case .meetingProcessingFinished:
            result["outcome"] = label("outcome", AnalyticsMeetingProcessingOutcome.self)
            result["stage"] = label("stage", AnalyticsMeetingProcessingStage.self)
            result["trigger"] = label("trigger", AnalyticsMeetingProcessingTrigger.self)
        case .meetingRecordingFinished:
            result["stop_kind"] = label("stop_kind", AnalyticsMeetingStopKind.self)
            result["mute_observation"] = label("mute_observation", AnalyticsMeetingMuteObservation.self)
            for key in ["mute_sync", "call_mute_seen", "manual_mute_used"] {
                if let value = stored[key] as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() { result[key] = value }
            }
        default: return nil
        }
        if self != .meetingPromptClosed {
            result["capture_mode"] = label("capture_mode", AnalyticsMeetingCaptureMode.self)
            if stored["duration_bucket"] != nil { result["duration_bucket"] = label("duration_bucket", AnalyticsMeetingDuration.self) }
        }
        let app = text("meeting_app")
        result["meeting_app"] = app == "none" || AnalyticsMeetingApp.registeredModuleIDs.contains(app) ? app : "other"
        // eventForUpload has already replaced both hardware fields with local measurements.
        result["ram_gb"] = stored["ram_gb"]
        result["chip"] = stored["chip"]
        return result
    }
}
