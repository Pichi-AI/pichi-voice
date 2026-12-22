import Foundation
import UserNotifications

extension NotificationService {
    /// Tells the person that a meeting stopped recording by itself. The recording pill only disappears,
    /// so without this the rest of the call goes unrecorded unnoticed.
    static func showInterruptedMeetingIfNeeded(for report: MeetingActivityReport) {
        guard let content = self.interruptedMeetingContent(for: report) else { return }
        // The center calls back on its own queue.
        Task {
            let center = UNUserNotificationCenter.current()
            do {
                guard try await center.requestAuthorization(options: [.alert, .sound]) else { return }
                try await center.add(UNNotificationRequest(
                    identifier: "meeting-interrupted-\(UUID().uuidString)", content: content, trigger: nil
                ))
            } catch {
                DebugLogger.shared.warning(
                    "Failed to show the interrupted meeting notification: \(error.localizedDescription)",
                    source: "NotificationService"
                )
            }
        }
    }

    static func interruptedMeetingContent(for report: MeetingActivityReport) -> UNNotificationContent? {
        guard case .recordingFinished(_, stop: .unexpected, _) = report else { return nil }
        let content = UNMutableNotificationContent()
        content.title = AppLocalization.text("Meeting recording was interrupted")
        content.body = AppLocalization.text("The meeting is no longer being recorded. Click to see what was saved.")
        content.sound = .default
        content.userInfo = [UserInfoKey.kind: Kind.meetingRecordingInterrupted]
        return content
    }
}
