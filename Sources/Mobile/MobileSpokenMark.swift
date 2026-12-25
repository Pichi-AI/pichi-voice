import UIKit

/// The light on the word being said. It rests while the word lasts and then darts to the next one,
/// with paler shadows of itself that catch up a moment later.
final class MobileSpokenMark: UIView {
    /// Each part follows the word more slowly than the one before and can be seen less. The first one is the light itself.
    private struct Part {
        let view: UIView
        let duration: TimeInterval
        let bounce: CGFloat
        let alpha: CGFloat
    }

    private static let away: CGFloat = 18
    /// XCUITest touches nothing while something moves, and this light moves as long as the sound plays.
    private static let isStill = ProcessInfo.processInfo.environment["PICHI_UI_STILL_LIGHT"] == "1"

    var radius: CGFloat = 0 { didSet { self.parts.forEach { $0.view.layer.cornerRadius = self.radius } } }
    /// Where the light is, or is on its way to.
    private(set) var place: CGRect?
    private let parts: [Part]

    init() {
        self.parts = [(0.24, 0.18, 1), (0.42, 0.08, 0.45), (0.62, 0, 0.25)].map {
            Part(view: UIView(), duration: $0.0, bounce: $0.1, alpha: $0.2)
        }
        super.init(frame: .zero)
        self.isUserInteractionEnabled = false
        for part in self.parts.reversed() {
            part.view.alpha = 0
            part.view.layer.cornerCurve = .continuous
            self.addSubview(part.view)
        }
        // The parts cover each other and become a veil only together, so their edges cannot be seen inside the light.
        let layer = self.parts[0].view.layer
        layer.shadowOpacity = 1
        layer.shadowRadius = 5
        layer.shadowOffset = CGSize(width: 0, height: 2)
        self.colour()
        self.registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (mark: MobileSpokenMark, _: UITraitCollection) in mark.colour() }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    override func tintColorDidChange() {
        super.tintColorDidChange()
        self.colour()
    }

    /// Goes to a word. Without a place the light goes out where it is.
    func move(to place: CGRect?, animated: Bool = true) {
        guard place != self.place else { return }
        let animated = animated && !Self.isStill
        let last = self.place
        self.place = place
        guard let place else { return UIView.animate(withDuration: animated ? 0.25 : 0) { self.show(false) } }
        guard animated, self.window != nil, !UIAccessibility.isReduceMotionEnabled else {
            UIView.performWithoutAnimation { self.parts.forEach { $0.view.layer.removeAllAnimations(); $0.view.frame = place } }
            return UIView.animate(withDuration: animated ? 0.15 : 0) { self.show(true) }
        }
        // Between lines it does not fly over the text: it leaves at one end and comes in at the other.
        if last.map({ abs($0.midY - place.midY) > place.height / 2 }) ?? true { self.leave(last, for: place) }
        for part in self.parts {
            UIView.animate(springDuration: part.duration, bounce: part.bounce, options: [.beginFromCurrentState, .allowUserInteraction]) {
                part.view.frame = place
                part.view.alpha = part.alpha
            }
        }
    }

    private func leave(_ last: CGRect?, for place: CGRect) {
        let isForward = last.map { $0.midY < place.midY } ?? true, step = isForward ? Self.away : -Self.away
        if let last {
            let copy = UIView(frame: last)
            copy.backgroundColor = self.tintColor
            copy.layer.cornerRadius = self.radius
            copy.layer.cornerCurve = .continuous
            self.insertSubview(copy, at: 0)
            UIView.animate(withDuration: 0.2, delay: 0, options: .curveEaseOut) {
                copy.frame = last.offsetBy(dx: step, dy: 0)
                copy.alpha = 0
            } completion: { _ in copy.removeFromSuperview() }
        }
        UIView.performWithoutAnimation {
            for part in self.parts {
                part.view.layer.removeAllAnimations()
                part.view.frame = place.offsetBy(dx: -step, dy: 0)
                part.view.alpha = 0
            }
        }
    }

    private func show(_ isShown: Bool) { self.parts.forEach { $0.view.alpha = isShown ? $0.alpha : 0 } }

    private func colour() {
        // On black the same veil can hardly be seen.
        self.alpha = self.traitCollection.userInterfaceStyle == .dark ? 0.5 : 0.26
        self.parts.forEach { $0.view.backgroundColor = self.tintColor }
        self.parts[0].view.layer.shadowColor = self.tintColor.resolvedColor(with: self.traitCollection).cgColor
    }
}
