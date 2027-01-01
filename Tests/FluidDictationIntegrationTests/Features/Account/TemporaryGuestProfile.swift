@testable import FluidVoice_Debug
import Foundation

/// A test guest never owns the host's diagnostic file. Bind it before the
/// temporary selection, even when this suite is first in a filtered run.
@MainActor
struct TemporaryGuestProfile {
    private let original = PrivateProfileStorage.current
    private let admitted = PrivateProfileStorage.acceptsNewWork
    let profile: PrivateProfileSnapshot

    init(root: URL) throws {
        _ = FileLogger.shared
        self.profile = try PrivateProfileStorage.proposed(context: nil, generation: UUID(), legacyRootDirectory: root)
        PrivateProfileStorage.select(self.profile)
    }

    func restore() {
        PrivateProfileStorage.select(self.original)
        if !self.admitted { PrivateProfileStorage.closeAdmission() }
    }
}
