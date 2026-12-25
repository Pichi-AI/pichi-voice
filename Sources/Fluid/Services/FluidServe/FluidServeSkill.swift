import Foundation

/// What identifies the `pichimeet` skill that earlier builds installed, so the app can recognise and retire it.
/// The app no longer writes the skill; the plugin replaced it.
nonisolated enum FluidServeSkill {
    static let name = "pichimeet"
    /// The name builds before the rename installed. Only the retirement reads it.
    static let legacyName = "fluidmeet"
    /// Ownership is tied to the signed installation namespace, never its appearance.
    static func marker(ownerBundleIdentifier: String) -> String {
        "<!-- Local meeting skill owner: \(ownerBundleIdentifier) -->"
    }

    static func isOurs(_ text: String, ownerBundleIdentifier: String) -> Bool {
        text.contains(self.marker(ownerBundleIdentifier: ownerBundleIdentifier))
    }
}
