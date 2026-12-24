import Foundation

extension CommandFailurePresentation {
    /// FluidVoice recognises a failed connection by its English opening. Pichi writes failures in the interface
    /// language, and a chat keeps the words it was written in, so the opening of every language counts.
    static func interfaceSummary(for message: String) -> String? {
        let key = "Network error: %@"
        let prefix = "Error: "
        let failure = message.hasPrefix(prefix) ? message.dropFirst(prefix.count) : message[...]
        let isNetwork = PichiInterfaceLanguage.allCases.contains { language in
            let opening = AppLocalization.text(key, language: language, bundle: .main).replacingOccurrences(of: "%@", with: "")
            return !opening.isEmpty && failure.hasPrefix(opening)
        }
        return self.summary(for: isNetwork ? key : message)
    }
}
