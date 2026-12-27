import UIKit

/// The light on the word being said. It rests while the word lasts and then darts to the next one,
/// with paler shadows of itself that catch up a moment later.
final class MobileSpokenMark: UIView {
    /// XCUITest touches nothing while something moves, and this light moves as long as the sound plays.
    private static let isStill = ProcessInfo.processInfo.environment["PICHI_UI_STILL_LIGHT"] == "1"

    var radius: CGFloat = 0 { didSet { self.parts.forEach { $0.layer.cornerRadius = self.radius } } }
    /// Where the light is, or is on its way to.
    private(set) var place: CGRect?
    private let parts = SpokenLight.parts.map { _ in UIView() }

    init() {
        super.init(frame: .zero)
        self.isUserInteractionEnabled = false
        for part in self.parts.reversed() {
            part.alpha = 0
            part.layer.cornerCurve = .continuous
            self.addSubview(part)
        }
        // The parts cover each other and become a veil only together, so their edges cannot be seen inside the light.
        let layer = self.parts[0].layer
        layer.shadowOpacity = 1
        layer.shadowRadius = SpokenLight.shadowRadius
        layer.shadowOffset = SpokenLight.shadowOffset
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
        guard let place else { return UIView.animate(withDuration: animated ? SpokenLight.fading : 0) { self.show(false) } }
        guard animated, self.window != nil, !UIAccessibility.isReduceMotionEnabled else {
            UIView.performWithoutAnimation { self.parts.forEach { $0.layer.removeAllAnimations(); $0.frame = place } }
            return UIView.animate(withDuration: animated ? SpokenLight.appearing : 0) { self.show(true) }
        }
        if let step = SpokenLight.step(from: last, to: place) { self.leave(last, for: place, by: step) }
        for (view, part) in zip(self.parts, SpokenLight.parts) {
            UIView.animate(springDuration: part.duration, bounce: part.bounce, options: [.beginFromCurrentState, .allowUserInteraction]) {
                view.frame = place
                view.alpha = part.alpha
            }
        }
    }

    private func leave(_ last: CGRect?, for place: CGRect, by step: CGFloat) {
        if let last {
            let copy = UIView(frame: last)
            copy.backgroundColor = self.tintColor
            copy.layer.cornerRadius = self.radius
            copy.layer.cornerCurve = .continuous
            self.insertSubview(copy, at: 0)
            UIView.animate(withDuration: SpokenLight.leaving, delay: 0, options: .curveEaseOut) {
                copy.frame = last.offsetBy(dx: step, dy: 0)
                copy.alpha = 0
            } completion: { _ in copy.removeFromSuperview() }
        }
        UIView.performWithoutAnimation {
            for part in self.parts {
                part.layer.removeAllAnimations()
                part.frame = place.offsetBy(dx: -step, dy: 0)
                part.alpha = 0
            }
        }
    }

    private func show(_ isShown: Bool) { zip(self.parts, SpokenLight.parts).forEach { $0.alpha = isShown ? $1.alpha : 0 } }

    private func colour() {
        self.alpha = SpokenLight.veil(isDark: self.traitCollection.userInterfaceStyle == .dark)
        self.parts.forEach { $0.backgroundColor = self.tintColor }
        self.parts[0].layer.shadowColor = self.tintColor.resolvedColor(with: self.traitCollection).cgColor
    }
}
