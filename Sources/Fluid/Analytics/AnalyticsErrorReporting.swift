import AVFoundation
import Foundation
import ScreenCaptureKit

nonisolated extension AnalyticsErrorCode {
    init?(_ error: Error) {
        guard !(error is CancellationError) else { return nil }
        self.init(
            domain: Self.reportedDomain((error as NSError).domain),
            code: Self.reportedToken(MeetingSessionFailure.diagnosticCaseCode(for: error))
        )
    }

    /// Reads back a `MeetingSessionFailure.diagnosticCode` from a log line under the same review.
    init(diagnosticCode: String) {
        guard let separator = diagnosticCode.lastIndex(of: ".") else {
            self.init(domain: "other", code: Self.approvedBareCodes.contains(diagnosticCode) ? diagnosticCode : "other")
            return
        }
        self.init(
            domain: Self.reportedDomain(String(diagnosticCode[..<separator])),
            code: Self.reportedToken(String(diagnosticCode[diagnosticCode.index(after: separator)...]))
        )
    }

    private static let approvedBareCodes: Set<String> = ["noSavedDirectory"]

    private static let appModulePrefix = String(String(reflecting: AnalyticsErrorCode.self).prefix { $0 != "." }) + "."

    // Third-party domains are not reviewed and may embed arbitrary text. App
    // Swift error types are reported by type name; anything else needs review.
    private static let approvedDomains: Set<String> = [
        NSURLErrorDomain, NSCocoaErrorDomain, NSPOSIXErrorDomain, NSOSStatusErrorDomain, NSMachErrorDomain,
        AVFoundationErrorDomain, SCStreamErrorDomain,
        "ASRService", "AppleSpeechProvider", "DashboardRecommendation", "FluidAudioProvider", "HF",
        "HistoryDatabase", "HistoryPersistence", "HistoryRecovery", "InferenceAPIController", "LLMClient",
        "LocalAPIAudioDecoder", "MeetingTitle", "MenuBarManager", "ModelDL", "NemotronProvider",
        "ParakeetRealtimeProvider", "PichiGigaAMProvider", "ProtectedRecording", "TranscriptionProvider",
        "WhisperProvider",
    ]

    private static func reportedDomain(_ domain: String) -> String {
        if domain.hasPrefix(Self.appModulePrefix) {
            return Self.reportedToken(domain.split(separator: ".").last.map(String.init) ?? "")
        }
        return Self.approvedDomains.contains(domain) ? domain : "other"
    }

    private static func reportedToken(_ value: String) -> String {
        let isToken = (1...64).contains(value.count) && value.unicodeScalars.allSatisfy {
            $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "_" || $0 == "-")
        }
        return isToken ? value : "other"
    }
}

extension AnalyticsErrorArea {
    init(_ operation: MeetingFailureOperation) {
        switch operation {
        case .start: self = .meetingStart
        case .startConfiguration: self = .meetingStartConfiguration
        case .stop: self = .meetingStop
        case .retry: self = .meetingRetry
        case .processing: self = .meetingProcessing
        case .save: self = .meetingSave
        case .unexpectedStop: self = .meetingUnexpectedStop
        case .microphoneToggle: self = .meetingMicrophoneToggle
        }
    }
}

extension AnalyticsService {
    func recordError(_ error: Error, area: AnalyticsErrorArea) {
        guard let code = AnalyticsErrorCode(error) else { return }
        self.recordError(area: area, code: code)
    }
}
