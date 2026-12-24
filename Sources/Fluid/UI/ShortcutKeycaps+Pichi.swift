import Foundation

/// Pichi: a shortcut's name arrives in the interface language ("Левая ⌘ + Пробел"), while the keycap rules read
/// English names. Matching keys by their English names keeps the same order and the same dropped side in every language.
extension ShortcutKeycaps {
    /// The names `HotkeyShortcut.displayString` translates and the keycap rules look for.
    private static let translatedNames = [
        "Left ⌘", "Right ⌘", "Left ⌥", "Right ⌥", "Left ⌃", "Right ⌃", "Left ⇧", "Right ⇧",
        "Escape", "Delete", "Return", "Space", "Tab",
    ]

    static func localizedCaps(for displayString: String, preservingModifierSides: Bool = false) -> [String] {
        let separator = " + "
        let english = Dictionary(self.translatedNames.map { (AppLocalization.text($0), $0) }, uniquingKeysWith: { first, _ in first })
        let plain = displayString.components(separatedBy: separator).map { english[$0] ?? $0 }.joined(separator: separator)
        return self.caps(for: plain, preservingModifierSides: preservingModifierSides)
            .map { $0.count > 1 ? AppLocalization.text($0) : $0 }
    }
}
