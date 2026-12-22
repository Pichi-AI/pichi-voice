@testable import FluidVoice_Debug
import XCTest

/// Pichi: ordinary model work and an exclusive meeting attempt retire a preparation that was loaded
/// while idle before they take their own admission, and an idle preparation is never mistaken for work.
@MainActor
final class PichiMeetingModelIdleAdmissionTests: XCTestCase {
    private final class Retirements { var count = 0 }

    private func prepareIdle(_ coordinator: MeetingModelResidencyCoordinator, identity: String = "idle-model") throws -> Retirements {
        let retirements = Retirements()
        try coordinator.beginIdlePreparation(
            token: MeetingIdlePreparationToken(id: UUID()), identity: identity,
            adopt: { nil }, retire: { retirements.count += 1 }
        )
        return retirements
    }

    func testIdlePreparationBlocksOrdinaryAdmissionUntilRetired() async throws {
        let coordinator = MeetingModelResidencyCoordinator()
        let retirements = try self.prepareIdle(coordinator)
        XCTAssertThrowsError(try coordinator.beginOperation(owner: "speech", modelID: "m")) { error in
            guard case MeetingModelResidencyError.busy? = error as? MeetingModelResidencyError else { return XCTFail("\(error)") }
        }

        let token = try await coordinator.beginOperationRetiringIdle(owner: "speech", modelID: "m")

        XCTAssertEqual(retirements.count, 1, "The idle preparation is retired exactly once")
        XCTAssertTrue(coordinator.hasOrdinaryOperations)
        coordinator.endOperation(token)
        XCTAssertFalse(coordinator.hasOrdinaryOperations, "Ending the operation releases admission")
    }

    func testVetoingAdmissionAlsoRetiresTheIdlePreparationFirst() async throws {
        let coordinator = MeetingModelResidencyCoordinator()
        let retirements = try self.prepareIdle(coordinator)

        let token = try await coordinator.vetoOrBeginOperationRetiringIdle(owner: "speech", modelID: "m", vetoDuringMeeting: false)

        XCTAssertEqual(retirements.count, 1)
        let admitted = try XCTUnwrap(token, "Outside a meeting nothing vetoes the operation")
        coordinator.endOperation(admitted)
        XCTAssertFalse(coordinator.hasOrdinaryOperations)
    }

    func testExclusiveAttemptRetiresAnIdlePreparationItCannotAdopt() async throws {
        let coordinator = MeetingModelResidencyCoordinator()
        let retirements = try self.prepareIdle(coordinator)
        var received: MeetingIdlePreparedResourceClaim?
        var ran = false

        try await coordinator.withExclusive(
            attemptID: UUID(), participants: [], idleResourceIdentity: "idle-model"
        ) { claim in
            received = claim
            ran = true
        }

        XCTAssertTrue(ran)
        XCTAssertNil(received, "A preparation that cannot be adopted yields no claim")
        XCTAssertEqual(retirements.count, 1, "The unadopted preparation is retired, not left loaded")
        XCTAssertFalse(coordinator.isExclusive, "The attempt releases exclusivity when it finishes")
    }

    func testExclusiveAttemptWithoutAMatchingIdentityRetiresTheIdlePreparation() async throws {
        let coordinator = MeetingModelResidencyCoordinator()
        let retirements = try self.prepareIdle(coordinator)

        try await coordinator.withExclusive(attemptID: UUID(), participants: [], idleResourceIdentity: "another-model") { claim in
            XCTAssertNil(claim)
        }

        XCTAssertEqual(retirements.count, 1)
        XCTAssertFalse(coordinator.isExclusive)
    }
}
