import Foundation
import UserNotifications

extension NotificationService {
    /// Tells the person that a meeting stopped recording by itself. The recording pill only disappears,
    /// so without this the rest of the call goes unrecorded unnoticed.
    static func showInterruptedMeetingIfNeeded(for report: MeetingActivityReport) {
        guard let content = self.interruptedMeetingContent(for: report) else { return }
        Task {
            guard await self.requestPermission(options: [.alert, .sound]) else { return }
            _ = await self.send(content, identifier: "meeting-interrupted-\(UUID().uuidString)")
        }
    }

    static func interruptedMeetingContent(for report: MeetingActivityReport) -> UNNotificationContent? {
        guard case .recordingFinished(_, stop: .unexpected, _) = report else { return nil }
        let content = UNMutableNotificationContent()
        content.title = AppLocalization.text("Meeting recording was interrupted")
        content.body = AppLocalization.text("The meeting is no longer being recorded. Click to see what was saved.")
        content.sound = .default
        content.userInfo = Payload.meetingRecordingInterrupted.userInfo
        return content
    }
}
