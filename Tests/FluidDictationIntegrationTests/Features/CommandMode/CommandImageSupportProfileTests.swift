@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Whether a model accepts images is provider and model metadata, which Pichi keeps per private
/// profile, as it does for temperature support. What one profile learned stays out of the guest
/// defaults and other profiles, and a model listing that finishes after the profile changed
/// writes nothing into the next one.
@MainActor
final class CommandImageSupportProfileTests: XCTestCase {
    private let endpoint = "https://image-support.invalid/v1"

    func testImageSupportStaysWithTheProfileThatLearnedIt() throws {
        let originalProfile = PrivateProfileStorage.current
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("CommandImageSupportProfile-\(UUID().uuidString)", isDirectory: true)
        let guestSuite = "CommandImageSupportProfile.\(UUID().uuidString)"
        let guestDefaults = try XCTUnwrap(UserDefaults(suiteName: guestSuite))
        let guest = try PrivateProfileStorage.proposed(context: nil, generation: UUID(), legacyRootDirectory: root)
        let identity = AccountIdentity(
            issuer: "https://identity.invalid/command-image-support",
            subject: UUID().uuidString,
            internalUserID: "synthetic"
        )
        let accountA = try PrivateProfileStorage.proposed(
            context: AccountContext(identity: identity, organizationID: "organization", workspaceID: "A", generation: UUID()),
            generation: UUID(),
            legacyRootDirectory: root
        )
        let accountB = try PrivateProfileStorage.proposed(
            context: AccountContext(identity: identity, organizationID: "organization", workspaceID: "B", generation: UUID()),
            generation: UUID(),
            legacyRootDirectory: root
        )
        let accountDomains = [accountA, accountB].map { AppBrand.storageNamespace + ".private-profile." + $0.id }
        defer {
            PrivateProfileStorage.select(originalProfile)
            guestDefaults.removePersistentDomain(forName: guestSuite)
            for domain in accountDomains {
                UserDefaults(suiteName: domain)?.removePersistentDomain(forName: domain)
            }
            try? FileManager.default.removeItem(at: root)
        }
        // Follows the selected profile like `ModelImageSupport.shared`, over an isolated guest domain.
        let support = ModelImageSupport(defaults: PrivateProfileDefaults(guestDefaults: guestDefaults))

        PrivateProfileStorage.select(accountA)
        support.record(["vision-model": true], baseURL: self.endpoint)
        let lateListing = support.boundForOperation()
        XCTAssertEqual(support.isSupported("vision-model", baseURL: self.endpoint), true)

        PrivateProfileStorage.select(accountB)
        XCTAssertNil(support.isSupported("vision-model", baseURL: self.endpoint), "another profile cannot read what A learned")
        lateListing.record(["late-model": true], baseURL: self.endpoint)
        XCTAssertNil(support.isSupported("late-model", baseURL: self.endpoint), "a listing started in A writes nothing into B")

        PrivateProfileStorage.select(guest)
        XCTAssertNil(support.isSupported("vision-model", baseURL: self.endpoint), "the guest profile cannot read what A learned")
        XCTAssertNil(guestDefaults.object(forKey: "ModelImageSupportByEndpoint"), "nothing reached the guest defaults")

        PrivateProfileStorage.select(accountA)
        XCTAssertEqual(support.isSupported("vision-model", baseURL: self.endpoint), true, "A keeps what it learned")
        XCTAssertNil(support.isSupported("late-model", baseURL: self.endpoint), "the late listing write was dropped")
    }

    func testSharedStoreFollowsTheSelectedProfile() {
        // A store over ordinary defaults has no profile to bind and returns itself.
        let plain = ModelImageSupport(defaults: .standard)
        XCTAssertTrue(plain.boundForOperation() === plain)
        XCTAssertFalse(
            ModelImageSupport.shared.boundForOperation() === ModelImageSupport.shared,
            "the shared store reads and writes the selected profile's defaults"
        )
    }
}
