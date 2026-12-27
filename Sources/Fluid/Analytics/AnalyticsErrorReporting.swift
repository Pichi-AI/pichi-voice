import Foundation

nonisolated extension AnalyticsErrorCode {
    init?(_ error: Error) {
        guard !(error is CancellationError) else { return nil }
        self.init(
            domain: Self.reportedDomain(error),
            code: Self.reportedToken(MeetingSessionFailure.diagnosticCaseCode(for: error))
        )
    }

    private static let appModulePrefix = String(String(reflecting: AnalyticsErrorCode.self).prefix { $0 != "." }) + "."

    // Third-party domains are not reviewed and may embed arbitrary text. App
    // Swift error types are reported by type name; anything else needs review.
    private static func reportedDomain(_ error: Error) -> String {
        let domain = (error as NSError).domain
        if domain.hasPrefix(Self.appModulePrefix), domain == String(reflecting: type(of: error)) {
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
