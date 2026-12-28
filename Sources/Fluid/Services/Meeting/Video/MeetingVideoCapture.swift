import CoreGraphics
import CoreMedia
import ScreenCaptureKit

nonisolated protocol MeetingVideoCaptureStream: AnyObject, Sendable {
    /// Begins to stop. Any thread, once. Whatever arrives later is ignored.
    func stop()
}

nonisolated enum MeetingVideoCaptureEvent: @unchecked Sendable {
    /// The system captures the window. A minimized one may send no picture for long after it.
    case started
    /// The time is on the host clock.
    case picture(CVPixelBuffer, capturedAt: CMTime)
    /// The capture has ended by itself. The code of the system's error.
    case failed(code: Int)
}

nonisolated enum MeetingVideoCapture {
    enum Failure: Error { case unavailable }

    /// Returns before the capture runs: starting is slow, and so its errors come as events. Any thread may send events.
    typealias Open = @Sendable (MeetingVideoWindow, @escaping @Sendable (MeetingVideoCaptureEvent) -> Void) throws -> any MeetingVideoCaptureStream

    static let stoppedByPersonCode = SCStreamError.Code.userStopped.rawValue

    static let system: Open = { _, _ in throw Failure.unavailable }

    /// Where a window goes in the recorded picture: whole, undistorted, as large as fits, in the middle.
    /// Nil when nothing of it could be seen. Points or pixels give the same answer.
    static func placement(of window: CGSize, in picture: CGSize = MeetingVideoEncoder.pictureSize) -> CGRect? {
        guard window.width > 0, window.height > 0, window.width.isFinite, window.height.isFinite else { return nil }
        let scale = min(picture.width / window.width, picture.height / window.height)
        // Color is stored once for every 2×2 pixels: an odd edge would mix with the background.
        let width = (window.width * scale / 2).rounded() * 2, height = (window.height * scale / 2).rounded() * 2
        guard width > 0, height > 0 else { return nil }
        return CGRect(
            x: ((picture.width - width) / 4).rounded(.down) * 2,
            y: ((picture.height - height) / 4).rounded(.down) * 2,
            width: width,
            height: height
        )
    }
}
