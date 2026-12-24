import Foundation

extension SettingsStore {
    /// Cleanup styles belong to the private profile, so every profile gets the default apps and websites of its own.
    /// The app's launch does this only for the profile that is open at that moment.
    @discardableResult
    static func placeDefaultCleanupTargets(in profile: PrivateProfileSnapshot) -> Task<Void, Never> {
        Task.detached(priority: .utility) {
            let installed = CleanupMode.installedDefaultAppIDs()
            await MainActor.run {
                guard PrivateProfileStorage.current == profile, PrivateProfileStorage.isReadable(profile) else { return }
                SettingsStore.shared.addInstalledDefaultApps(installed: installed)
                SettingsStore.shared.addDefaultWebsites()
            }
        }
    }
}
