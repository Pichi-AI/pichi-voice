import CoreGraphics

nonisolated enum MeetingVideoCapture {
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
