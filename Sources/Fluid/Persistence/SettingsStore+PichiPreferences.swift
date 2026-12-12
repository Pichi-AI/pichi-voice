import Foundation
import Combine

extension SettingsStore {
    /// Read an explicit choice before applying the distribution's first-run default.
    static func onboardingLanguagePreference(in defaults: UserDefaults, defaultLanguageID: String) -> String {
        let stored = defaults.string(forKey: Keys.onboardingSelectedLanguageID)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return stored.flatMap { $0.isEmpty ? nil : $0 } ?? defaultLanguageID
    }

    /// Full dictated phrases are a separate opt-in from bounded pronunciation clips.
    var dictionaryCorrectionArchiveEnabled: Bool {
        get { self.defaults.object(forKey: Keys.dictionaryCorrectionArchiveEnabled) as? Bool ?? false }
        set {
            objectWillChange.send()
            self.defaults.set(newValue, forKey: Keys.dictionaryCorrectionArchiveEnabled)
        }
    }

    /// Whether Command Mode may send screenshots and images to its model: nil until the profile is asked, then
    /// its answer. Kept in the profile like the screen consents of Dictation and Edit Mode, and left out of backups.
    var commandModeImageSharing: Bool? {
        get { self.defaults.object(forKey: Keys.commandModeImageSharing) as? Bool }
        set {
            guard newValue != self.commandModeImageSharing else { return }
            objectWillChange.send()
            self.defaults.set(newValue, forKey: Keys.commandModeImageSharing)
        }
    }

    var interfaceLanguage: PichiInterfaceLanguage {
        get { .stored(in: self.defaults) }
        set {
            guard newValue != self.interfaceLanguage else { return }
            objectWillChange.send()
            newValue.persist(in: self.defaults)
            AppLocalization.configureApplicationLanguage()
            NotificationCenter.default.post(name: AppLocalization.languageChanged, object: nil)
        }
    }
}
