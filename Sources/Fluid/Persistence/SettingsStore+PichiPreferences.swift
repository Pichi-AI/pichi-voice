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
