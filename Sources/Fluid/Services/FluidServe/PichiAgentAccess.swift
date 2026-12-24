import Foundation

/// The user's consent, one switch for each kind of recording, all off until turned on in the application.
///
/// The switch for meetings keeps its earlier key, so whoever shared meetings before shares exactly that
/// and nothing more. The values are read only through `FluidServeMeetings.appPreference`, which never
/// looks at this process's arguments or environment.
nonisolated enum PichiAgentAccess {
    static let transcriptionsKey = "PichiAgentTranscriptionAccessEnabled"
    static let dictationsKey = "PichiAgentDictationAccessEnabled"
    /// The application's own local API switch and port. The helper reads them to know where to ask for a transcription.
    static let localAPIEnabledKey = "LocalAPIEnabled"
    static let localAPIPortKey = "LocalAPIPort"

    static func key(for kind: PichiAgentRecordKind) -> String {
        switch kind {
        case .meeting: FluidServeMeetings.accessDefaultsKey
        case .transcription: self.transcriptionsKey
        case .dictation: self.dictationsKey
        }
    }

    /// Only a stored yes opens a kind; a missing or unreadable value keeps it closed.
    static func openKinds(_ preference: (String) -> Any?) -> Set<PichiAgentRecordKind> {
        Set(PichiAgentRecordKind.allCases.filter {
            // The number 1 also converts to `true`; the application never saves one.
            guard let value = preference(self.key(for: $0)), CFGetTypeID(value as CFTypeRef) == CFBooleanGetTypeID() else { return false }
            return value as? Bool == true
        })
    }
}
