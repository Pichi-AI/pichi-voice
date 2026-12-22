import Foundation

/// A stable injection point for existing SettingsStore and AppStorage consumers.
/// Account reads use the explicit persistent domain, because UserDefaults suites
/// otherwise search the application domain and expose legacy guest preferences.
nonisolated final class PrivateProfileDefaults: UserDefaults, @unchecked Sendable {
    static let shared = PrivateProfileDefaults()
    static let sharedDeviceKeys: Set<String> = [
        // Installation wizard gates survive sign-in, including an explicit replay.
        // Model, provider, privacy and speech-language choices remain private.
        "OnboardingCompleted", "OnboardingCurrentStep", "ManualOnboardingResetRequested",
        "ManualOnboardingResetRequestedAt", "MobileSetupVersion", "MobileSetupStep", "MobileSetupReplay",
        "MeetingAutoDetectBrowserDefaultEnabled",
        "PichiInterfaceLanguage", "AppleLanguages", "ThemePreference", "AccentColorOption",
        "ShowInDock", "IntendedDockVisibility", "ShowMainWindowAtLoginLaunch", "LaunchAtStartup",
        "LaunchAtStartupCompatibilityFallback", "AutoUpdateCheckEnabled", "ShowUpdatePopups",
        "UpdatePopupPreferenceRevision", "BetaReleasesEnabled", "UpdateChannelPreferenceRevision",
        "LastUpdateCheckDate", "UpdatePromptSnoozedUntil", "SnoozedUpdateVersion",
        "PreferredInputDeviceUID", "PreferredOutputDeviceUID", "MicrophonePriority",
        "SuppressedMicrophoneUIDs", "MicrophoneSelectionMode", "AppOnlyMicrophoneSelectionMigrationVersion"
    ]

    private let fixedProfile: PrivateProfileSnapshot?
    private let guestDefaults: UserDefaults
    private let lock = NSRecursiveLock()
    private var registered: [String: Any] = [:]

    init(profile: PrivateProfileSnapshot? = nil, guestDefaults: UserDefaults = .standard) {
        self.fixedProfile = profile
        self.guestDefaults = guestDefaults
        // The facade's own domain is never a source of persisted preferences.
        super.init(suiteName: nil)!
    }

    static func bound(to profile: PrivateProfileSnapshot) -> UserDefaults {
        let bound = PrivateProfileDefaults(profile: profile)
        bound.registered = shared.lock.withLock { shared.registered }
        return bound
    }

    /// File import is admitted while visible, but may finish after logout conceals its
    /// original profile. This capability has one fixed key and no hidden read operation.
    func admittedFileHistoryWrite() throws -> PrivateProfileFileHistoryWrite {
        let profile = self.profile
        guard self.readable(profile), PrivateProfileStorage.acceptsNewWork else { throw CancellationError() }
        let destination = profile.isGuest ? self.guestDefaults : self.suite(profile)
        guard self.readable(profile), PrivateProfileStorage.acceptsNewWork else { throw CancellationError() }
        return PrivateProfileFileHistoryWrite(profile: profile, destination: destination)
    }

    var selectedProfile: PrivateProfileSnapshot { self.profile }

    private var profile: PrivateProfileSnapshot { self.fixedProfile ?? PrivateProfileStorage.current }
    private func readable(_ profile: PrivateProfileSnapshot) -> Bool {
        let selected = PrivateProfileStorage.current
        return profile.isReadable && selected.isReadable && selected.id == profile.id && selected.generation == profile.generation
    }
    private func domain(_ profile: PrivateProfileSnapshot) -> String {
        AppBrand.storageNamespace + ".private-profile." + profile.id
    }
    private func suite(_ profile: PrivateProfileSnapshot) -> UserDefaults {
        UserDefaults(suiteName: self.domain(profile))!
    }

    override func object(forKey key: String) -> Any? {
        if Self.sharedDeviceKeys.contains(key) { return self.guestDefaults.object(forKey: key) }
        let profile = self.profile
        guard self.readable(profile) else { return nil }
        if profile.isGuest { return self.guestDefaults.object(forKey: key) }
        // Do not call suite.object(forKey:), which searches the guest app domain. Read the one
        // key from the explicit persistent domain, without copying the rest of the domain.
        let stored: Any? = CFPreferencesCopyValue(key as CFString, self.domain(profile) as CFString,
                                                  kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        let value = stored ?? self.lock.withLock { self.registered[key] }
        return self.readable(profile) ? value : nil
    }
    override func set(_ value: Any?, forKey key: String) {
        if Self.sharedDeviceKeys.contains(key) { self.guestDefaults.set(value, forKey: key); return }
        let profile = self.profile
        guard self.readable(profile) else { return }
        let destination = profile.isGuest ? self.guestDefaults : self.suite(profile)
        destination.set(value, forKey: key)
        NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: self)
    }
    override func removeObject(forKey key: String) { self.set(nil, forKey: key) }
    override func register(defaults registrationDictionary: [String: Any]) {
        self.lock.withLock { self.registered.merge(registrationDictionary) { _, new in new } }
        // Guest behavior retains the existing application registration semantics.
        self.guestDefaults.register(defaults: registrationDictionary)
    }
    override func string(forKey key: String) -> String? {
        let value = self.object(forKey: key)
        if let value = value as? String { return value }
        return (value as? NSNumber)?.stringValue
    }
    override func array(forKey key: String) -> [Any]? { self.object(forKey: key) as? [Any] }
    override func dictionary(forKey key: String) -> [String: Any]? { self.object(forKey: key) as? [String: Any] }
    override func data(forKey key: String) -> Data? { self.object(forKey: key) as? Data }
    override func stringArray(forKey key: String) -> [String]? { self.object(forKey: key) as? [String] }
    override func bool(forKey key: String) -> Bool {
        let value = self.object(forKey: key)
        return (value as? NSNumber)?.boolValue ?? (value as? NSString)?.boolValue ?? false
    }
    override func integer(forKey key: String) -> Int {
        let value = self.object(forKey: key)
        return (value as? NSNumber)?.intValue ?? (value as? NSString)?.integerValue ?? 0
    }
    override func float(forKey key: String) -> Float {
        let value = self.object(forKey: key)
        return (value as? NSNumber)?.floatValue ?? (value as? NSString)?.floatValue ?? 0
    }
    override func double(forKey key: String) -> Double {
        let value = self.object(forKey: key)
        return (value as? NSNumber)?.doubleValue ?? (value as? NSString)?.doubleValue ?? 0
    }
    override func url(forKey key: String) -> URL? {
        if let value = self.object(forKey: key) as? URL { return value }
        if let path = self.string(forKey: key) { return URL(fileURLWithPath: path) }
        return nil
    }
    override func set(_ value: Bool, forKey key: String) { self.set(NSNumber(value: value), forKey: key) }
    override func set(_ value: Int, forKey key: String) { self.set(NSNumber(value: value), forKey: key) }
    override func set(_ value: Float, forKey key: String) { self.set(NSNumber(value: value), forKey: key) }
    override func set(_ value: Double, forKey key: String) { self.set(NSNumber(value: value), forKey: key) }
    override func set(_ url: URL?, forKey key: String) { self.set(url?.path, forKey: key) }
    override func dictionaryRepresentation() -> [String: Any] {
        let profile = self.profile
        var values = self.guestDefaults.dictionaryRepresentation().filter { Self.sharedDeviceKeys.contains($0.key) }
        guard self.readable(profile) else { return values }
        let privateValues = profile.isGuest ? self.guestDefaults.dictionaryRepresentation()
            : self.lock.withLock { self.registered }.merging(self.suite(profile).persistentDomain(forName: self.domain(profile)) ?? [:]) { _, saved in saved }
        values.merge(privateValues.filter { !Self.sharedDeviceKeys.contains($0.key) }) { _, new in new }
        return values
    }
    override func synchronize() -> Bool {
        let profile = self.profile
        guard self.readable(profile) else { return false }
        return (profile.isGuest ? self.guestDefaults : self.suite(profile)).synchronize()
    }
}

/// A concrete write-only file-history capability, not a general preferences bypass.
nonisolated final class PrivateProfileFileHistoryWrite: @unchecked Sendable {
    let profile: PrivateProfileSnapshot
    private let destination: UserDefaults
    private let lock = NSLock()
    private var active = true
    fileprivate init(profile: PrivateProfileSnapshot, destination: UserDefaults) {
        self.profile = profile; self.destination = destination
    }
    func save(_ data: Data) throws {
        try self.lock.withLock {
            let current = PrivateProfileStorage.current
            guard self.active, current.id == self.profile.id, current.generation == self.profile.generation else { throw CancellationError() }
            self.destination.set(data, forKey: "FileTranscriptionHistoryEntries")
            guard self.destination.synchronize() else { throw AccountError.isolationRequired }
        }
    }
    func finish() { self.lock.withLock { self.active = false } }
}
