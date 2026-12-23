import Combine
import Foundation

/// The user's consent for AI agents, one switch for each kind of recording. The bundled `pichivoice`
/// command reads the same keys from the application's settings, see `PichiAgentAccess`.
extension SettingsStore {
    func isOpenToAgents(_ kind: PichiAgentRecordKind) -> Bool {
        kind == .meeting ? self.fluidServeMeetingAccessEnabled : self.defaults.bool(forKey: PichiAgentAccess.key(for: kind))
    }

    func setOpenToAgents(_ kind: PichiAgentRecordKind, _ isOpen: Bool) {
        guard kind != .meeting else { return self.fluidServeMeetingAccessEnabled = isOpen }
        objectWillChange.send()
        self.defaults.set(isOpen, forKey: PichiAgentAccess.key(for: kind))
    }
}
