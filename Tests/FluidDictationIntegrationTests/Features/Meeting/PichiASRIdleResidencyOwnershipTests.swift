@testable import FluidVoice_Debug
import XCTest

/// Pichi: idle model preparation and the speech service share one residency coordinator, so a preparation
/// loaded while idle is retired by the same owner that admits the service's own work.
@MainActor
final class PichiASRIdleResidencyOwnershipTests: XCTestCase {
    func testServiceExposesTheCoordinatorItWasBuiltWith() {
        let coordinator = MeetingModelResidencyCoordinator()
        let service = ASRService(meetingModelResidency: coordinator)
        XCTAssertTrue(service.idleModelResidency === coordinator)
        XCTAssertFalse(service.idleModelResidency === MeetingModelResidencyCoordinator(),
                       "Another coordinator does not own this service's idle preparation")
    }

    func testIdlePreparationOnTheServiceCoordinatorBlocksThenAdmitsItsOperation() async throws {
        let coordinator = MeetingModelResidencyCoordinator()
        let service = ASRService(meetingModelResidency: coordinator)
        var retired = 0
        let owner = try XCTUnwrap(service.idleModelResidency)
        try owner.beginIdlePreparation(token: MeetingIdlePreparationToken(id: UUID()), identity: "idle", adopt: { nil }, retire: { retired += 1 })

        let token = try await owner.beginOperationRetiringIdle(owner: "speech", modelID: "m")

        XCTAssertEqual(retired, 1)
        coordinator.endOperation(token)
        XCTAssertFalse(coordinator.hasOrdinaryOperations)
    }
}
