import Foundation

nonisolated enum AnalyticsFailureLog {
    enum Queue: String { case profile, installation, meetingLogs = "meeting_logs" }

    static let write: @Sendable (String) -> Void = { DebugLogger.shared.info($0, source: "Analytics") }

    static func store(_ queue: Queue, operation: String, _ error: any Error) -> String? {
        guard !(error is CancellationError) else { return nil }
        return "Analytics store outcome=failed queue=\(queue.rawValue) operation=\(operation) "
            + "errorCode=\(MeetingSessionFailure.diagnosticCode(for: error))"
    }

    static func upload(_ queue: Queue, _ result: Result<Int, any Error>) -> String? {
        let detail: String
        switch result {
        case let .success(status):
            guard !(200..<300).contains(status) else { return nil }
            detail = "httpStatus=\(status)"
        case let .failure(error):
            guard !(error is CancellationError) else { return nil }
            detail = "errorCode=\(MeetingSessionFailure.diagnosticCode(for: error))"
        }
        return "Analytics upload outcome=failed queue=\(queue.rawValue) \(detail)"
    }
}
