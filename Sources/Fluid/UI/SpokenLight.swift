import CoreGraphics
import Foundation

/// How the light on the word being said looks and moves, the same on every device.
nonisolated enum SpokenLight {
    /// Each part follows the word more slowly than the one before and can be seen less. The first one is the light itself.
    struct Part {
        let duration: TimeInterval
        let bounce: CGFloat
        let alpha: CGFloat
    }

    static let parts = [Part(duration: 0.24, bounce: 0.18, alpha: 1), Part(duration: 0.42, bounce: 0.08, alpha: 0.45), Part(duration: 0.62, bounce: 0, alpha: 0.25)]
    static let shadowRadius: CGFloat = 5
    static let shadowOffset = CGSize(width: 0, height: 2)
    /// How long it takes to leave a line, to go out, and to appear where nothing may move.
    static let leaving = 0.2, fading = 0.25, appearing = 0.15
    private static let away: CGFloat = 18

    /// On black the same veil can hardly be seen.
    static func veil(isDark: Bool) -> CGFloat { isDark ? 0.5 : 0.26 }

    /// For what is said over several lines at once. It does not move.
    static func still(isDark: Bool) -> CGFloat { isDark ? 0.36 : 0.16 }

    /// The light is a little larger than its word.
    static func around(_ word: CGRect) -> CGRect { word.insetBy(dx: -3, dy: -1) }

    /// Between lines it does not fly over the text: it leaves at one end and comes in at the other. This is how far to
    /// the side it goes, and nil within a line.
    static func step(from last: CGRect?, to place: CGRect) -> CGFloat? {
        guard let last else { return self.away }
        guard abs(last.midY - place.midY) > place.height / 2 else { return nil }
        return last.midY < place.midY ? self.away : -self.away
    }
}
