import Foundation
import os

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
        "PichiInterfaceLanguage", "AppleLanguages", "ThemePreference", "AccentColorOption",
        "ShowInDock", "IntendedDockVisibility", "ShowMainWindowAtLoginLaunch", "LaunchAtStartup",
        "LaunchAtStartupCompatibilityFallback", "AutoUpdateCheckEnabled", "ShowUpdatePopups",
        "UpdatePopupPreferenceRevision", "BetaReleasesEnabled", "UpdateChannelPreferenceRevision",
        "LastUpdateCheckDate", "UpdatePromptSnoozedUntil", "SnoozedUpdateVersion",
        "PreferredInputDeviceUID", "PreferredOutputDeviceUID", "MicrophonePriority",
        "SuppressedMicrophoneUIDs", "MicrophoneSelectionMode", "AppOnlyMicrophoneSelectionMigrationVersion"
    ]

    /// Saved beside the first value and never removed. When macOS restarts or overloads its settings service, it can
    /// answer a running app with empty settings until the app is opened again, while their file stays intact. Every
    /// value then looks unset, and the next change of a list replaces the whole list. Settings without this mark
    /// whose file has it were not read, so the file answers for them.
    static let savedMark = "PichiSettingsSaved"

    private let fixedProfile: PrivateProfileSnapshot?
    private let guestDefaults: UserDefaults
    private let guestFile: URL?
    private let lock = NSRecursiveLock()
    private var registered: [String: Any] = [:]
    /// The domain and key of each setting removed here. The file of unread settings may still have it.
    private var removed: Set<[String?]> = []

    /// The file of other guest settings than the app's own is unknown unless it is given.
    init(profile: PrivateProfileSnapshot? = nil, guestDefaults: UserDefaults = .standard, guestFile: URL? = nil) {
        self.fixedProfile = profile
        self.guestDefaults = guestDefaults
        self.guestFile = guestFile ?? (guestDefaults === UserDefaults.standard ? Bundle.main.bundleIdentifier.map(Self.file(of:)) : nil)
        // The facade's own domain is never a source of persisted preferences.
        super.init(suiteName: nil)!
    }

    static func bound(to profile: PrivateProfileSnapshot) -> UserDefaults {
        let bound = PrivateProfileDefaults(profile: profile)
        (bound.registered, bound.removed) = shared.lock.withLock { (shared.registered, shared.removed) }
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

    private static func file(of domain: String) -> URL {
        URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).appendingPathComponent("Library/Preferences/\(domain).plist")
    }
    private static let reportUnread: Void = Logger(subsystem: AppBrand.storageNamespace, category: "Settings")
        .error("macOS answered with empty settings, their file is read instead")

    /// The settings of a signed-in profile have a domain of their own; `nil` means the guest settings.
    private func answer(_ key: String, _ domain: String?) -> Any? {
        guard let domain else { return self.guestDefaults.object(forKey: key) }
        // Do not call suite.object(forKey:), which searches the guest app domain. Read the one
        // key from the explicit persistent domain, without copying the rest of the domain.
        return CFPreferencesCopyValue(key as CFString, domain as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
    }
    /// The settings file, if macOS answered without reading it.
    private func unread(_ domain: String?) -> NSDictionary? {
        guard let file = domain.map(Self.file(of:)) ?? self.guestFile, self.answer(Self.savedMark, domain) == nil,
              let saved = NSDictionary(contentsOf: file), saved[Self.savedMark] != nil else { return nil }
        _ = Self.reportUnread
        return saved
    }
    private func value(_ key: String, _ domain: String?) -> Any? {
        self.answer(key, domain) ?? self.unread(domain).flatMap { saved in
            self.lock.withLock { self.removed.contains([domain, key]) } ? nil : saved[key]
        }
    }
    private func save(_ value: Any?, forKey key: String, _ domain: String?) {
        // A value of a signed-in profile never goes to the guest settings.
        guard let destination = domain.map({ UserDefaults(suiteName: $0) }) ?? self.guestDefaults else { return }
        self.lock.withLock {
            if value == nil { self.removed.insert([domain, key]) } else { self.removed.remove([domain, key]) }
        }
        destination.set(value, forKey: key)
        // Unread settings get no mark, or the rest of them would look unset.
        guard domain != nil || self.guestFile != nil, self.answer(Self.savedMark, domain) == nil, self.unread(domain) == nil else { return }
        destination.set(true, forKey: Self.savedMark)
    }

    override func object(forKey key: String) -> Any? {
        if Self.sharedDeviceKeys.contains(key) { return self.value(key, nil) }
        let profile = self.profile
        guard self.readable(profile) else { return nil }
        if profile.isGuest { return self.value(key, nil) }
        let value = self.value(key, self.domain(profile)) ?? self.lock.withLock { self.registered[key] }
        return self.readable(profile) ? value : nil
    }
    override func set(_ value: Any?, forKey key: String) {
        if Self.sharedDeviceKeys.contains(key) { self.save(value, forKey: key, nil); return }
        let profile = self.profile
        guard self.readable(profile) else { return }
        self.save(value, forKey: key, profile.isGuest ? nil : self.domain(profile))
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
