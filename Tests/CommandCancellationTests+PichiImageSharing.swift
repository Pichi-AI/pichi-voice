import Foundation

// Pichi: Command Mode sends images only with the profile's consent. The probe's settings double stands for a
// profile that allowed it, so the image checks of CommandCancellationTests.swift, a parent file, still send them.
extension SettingsStore {
    private static var imageSharing: Bool? = true

    var commandModeImageSharing: Bool? {
        get { Self.imageSharing }
        set { Self.imageSharing = newValue }
    }
}
