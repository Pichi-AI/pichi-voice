@testable import FluidVoice_Debug
import Foundation
import XCTest

extension CustomDictionaryManualEntryTests {
    /// The correction archive must not take over the host's diagnostic file
    /// or reopen a profile which had already stopped accepting work.
    func withSyntheticArchiveProfile(
        _ body: (PrivateProfileSnapshot, DictionaryCorrectionArchiveSaveCoordinator) async throws -> Void
    ) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ArchiveMerge-\(UUID())")
        let profile = PrivateProfileSnapshot(
            id: "archive-test-\(UUID())",
            context: nil,
            generation: UUID(),
            rootDirectory: root,
            legacyRootDirectory: root,
            isReadable: true
        )
        let guest = TemporaryGuestProfile(profile: profile)
        let coordinator = DictionaryCorrectionArchiveSaveCoordinator()
        defer {
            guest.restore()
            UserDefaults().removePersistentDomain(forName: AppBrand.storageNamespace + ".private-profile." + profile.id)
            try? FileManager.default.removeItem(at: root)
        }
        do {
            try await body(profile, coordinator)
        } catch {
            await coordinator.retireAndJoin()
            throw error
        }
        await coordinator.retireAndJoin()
    }
}
